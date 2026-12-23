//
//  ModelRuntime.swift
//  osaurus
//
//  Owns the lifecycle of MLX `ModelContainer` instances and submits each
//  request through `MLXBatchAdapter` (a thin wrapper over vmlx-swift's
//  `BatchEngine`). KV caching, tool-call parsing, and reasoning extraction
//  are entirely owned by vmlx-swift — see OSAURUS-INTEGRATION.md.
//

import CoreImage
import CryptoKit
import Darwin
import Foundation
import MLX
import MLXLLM
@preconcurrency import MLXLMCommon
import MLXVLM
import os.log

private let genLog = Logger(subsystem: "com.dinoki.osaurus", category: "Generation")

extension Notification.Name {
    /// Posted after the set of resident local model containers changes.
    /// The object is a revisioned `ModelRuntimeResidencySnapshot`.
    static let modelRuntimeResidencyChanged = Notification.Name("modelRuntimeResidencyChanged")
}

/// Owning-layer cause for a model-residency change. UI lifecycle recovery must
/// never infer intent from an empty resident-name list: only an exact
/// `.idlePolicy` decision associated with the current activation is recoverable.
enum ModelRuntimeResidencyChangeReason: String, Sendable, Equatable {
    case initial
    case load
    case idlePolicy
    case memoryPressure
    case handoff
    case modelSwitch
    case explicit
    case settingsClear
    case shutdown
}

/// Immutable, ordered runtime-residency event/query result.
struct ModelRuntimeResidencySnapshot: Sendable, Equatable {
    let names: [String]
    let revision: UInt64
    let reason: ModelRuntimeResidencyChangeReason
    let idleDecisionID: UInt64?
}

/// Atomic result used when a visible chat becomes active. The runtime cancels
/// the currently pending idle decision before returning. If that exact
/// decision had already crossed into unload, its identity is returned so the
/// controller may recover only the matching removal event.
struct ModelRuntimeChatActivationResidencySnapshot: Sendable, Equatable {
    let residency: ModelRuntimeResidencySnapshot
    let recoverableIdleDecisionID: UInt64?
}

/// Small value-type ledger shared by runtime publication and deterministic
/// tests. Keeping revision/reason/decision in one mutation prevents a
/// notification from pairing a new resident-name set with stale metadata.
struct ModelRuntimeResidencyLedger: Sendable {
    private(set) var revision: UInt64 = 0
    private var lastReason: ModelRuntimeResidencyChangeReason = .initial
    private var lastIdleDecisionID: UInt64?

    func snapshot(names: [String]) -> ModelRuntimeResidencySnapshot {
        ModelRuntimeResidencySnapshot(
            names: names.sorted(),
            revision: revision,
            reason: lastReason,
            idleDecisionID: lastIdleDecisionID
        )
    }

    mutating func record(
        names: [String],
        reason: ModelRuntimeResidencyChangeReason,
        idleDecisionID: UInt64? = nil
    ) -> ModelRuntimeResidencySnapshot {
        revision &+= 1
        lastReason = reason
        lastIdleDecisionID = idleDecisionID
        return snapshot(names: names)
    }
}

/// Request-owned allocator windows. A producer-drain callback and its outer
/// fallback may both finish the same request; only its first finish can remove
/// ownership or restore the shared allocator pool. Accessed on ModelRuntime's actor.
struct ModelRuntimeGenerationAllocatorWindows: Sendable {
    struct Token: Hashable, Sendable {
        fileprivate let id: UUID
        fileprivate var diagnosticID: String { String(id.uuidString.prefix(8)) }
    }

    private var active: Set<Token> = []

    var count: Int { active.count }

    mutating func begin() -> Token {
        let token = Token(id: UUID())
        active.insert(token)
        return token
    }

    @discardableResult
    mutating func finish(_ token: Token?, restoreWhenIdle: () -> Void) -> Bool {
        guard let token, active.remove(token) != nil else { return false }
        if active.isEmpty { restoreWhenIdle() }
        return true
    }
}

// Force-link both trampolines so ModelFactoryRegistry discovers them at runtime.
// `loadModelContainer` iterates factories in order — without touching each
// `.shared` the trampoline's static initializer may never run, and a model
// that isn't a VLM (e.g. MiniMax, Qwen, DeepSeek LLMs) would see the VLM
// factory fail its `unsupportedModelType` check and then find no LLM factory
// registered to take over, leaving the load hung or throwing silently.
private let _vlmFactory = MLXVLM.VLMModelFactory.shared
private let _llmFactory = MLXLLM.LLMModelFactory.shared

/// Whether a load may disturb the model someone is already using.
///
/// The runtime is strictly single-model by default: loading B evicts resident A
/// and cancels an in-flight load of A. That is fine when a human is waiting on
/// B — they asked for it. It is never fine on behalf of housekeeping (memory
/// distillation, voice-transcript cleanup, speculative warm-up, a cron-fired
/// agent), which must fill an *empty* slot or step aside.
///
/// This has to be enforced inside the actor, at the moment of eviction. Callers
/// used to probe `hasLoadInFlight()` / `hasResidentModelOther(than:)` and then
/// load on a later actor hop — a check-then-act race that loses whatever arrived
/// in between. `ModelRuntime` is reentrant across every `await`, so the only
/// atomic place to refuse is the same synchronous segment that observed the
/// conflict.
public enum ModelLoadIntent: Sendable, Equatable {
    /// A human is waiting on this load. May evict and cancel as needed.
    case interactive
    /// Housekeeping. Reuses a resident model or fills an empty slot; refuses
    /// rather than disturb a model that is resident or already loading.
    case background
    /// Restore the model that a user-visible residency handoff temporarily
    /// unloaded. Like an interactive load, this may evict a now-idle resident
    /// model. Unlike an interactive load, it must never cancel a different
    /// model whose cold load is already in flight: await that materialization,
    /// then re-evaluate residency and restore in actor order.
    case handoffRestore
}

/// Exact identity of one published local-model residency. The generation
/// changes every time a cold load is published, so an old handoff lease cannot
/// accidentally unload a later reload of the same model name (the ABA case).
struct ModelResidencyIdentity: Sendable, Equatable, Hashable {
    let modelName: String
    let generation: UUID
}

/// One handoff's exclusive claim over models it cold-loaded. This is separate
/// from the coarse request-source marker used by chat-close policy: a child
/// that merely reuses an API/plugin/local resident must never acquire this
/// token and therefore cannot unload that resident during transition/cleanup.
struct ModelResidencyOwnershipToken: Sendable, Equatable, Hashable {
    let id: UUID

    init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Bound by `ResidencyHandoff` only while its child body is running. Actor
/// calls inherit TaskLocal values, so the runtime can attach the token to the
/// loading-task record that actually creates a cold resident. Cache hits and
/// coalescing onto someone else's load never acquire it.
enum ModelResidencyOwnershipContext {
    @TaskLocal static var childOwnershipToken: ModelResidencyOwnershipToken?
}

public actor ModelRuntime {
    // MARK: - Types

    /// Thrown when a `.background` load would have evicted a resident model or
    /// cancelled an in-flight one. Callers are expected to treat this as "not
    /// now" — skip the housekeeping, or retry later — never as a hard failure.
    public struct ResidencyRefusedError: Error, LocalizedError, Sendable, Equatable {
        public enum Conflict: Sendable, Equatable {
            /// A different model is resident and would have been evicted.
            case wouldEvictResident(String)
            /// A different model is mid-load and would have been cancelled.
            case wouldCancelLoadInFlight(String)
            /// A local image or video job is preparing, running, or held hot in a batch loop.
            case localMediaJobActive
        }

        public let requestedModel: String
        public let conflict: Conflict

        public var errorDescription: String? {
            switch conflict {
            case .wouldEvictResident(let resident):
                return
                    "Skipped background load of '\(requestedModel)': it would evict '\(resident)', which is in use"
            case .wouldCancelLoadInFlight(let loading):
                return
                    "Skipped background load of '\(requestedModel)': it would cancel the in-flight load of '\(loading)'"
            case .localMediaJobActive:
                return
                    "Skipped background load of '\(requestedModel)': a local image or video job is currently active or preparing"
            }
        }
    }

    /// Fine-grained classification of why a resident model is currently active
    /// rather than idle. Inspected atomically across both vMLX and TREX residents.
    enum ResidencyBlocker: String, Sendable, Hashable, Equatable {
        case lease
        case generationTask
        case loading
        case voiceCall
        case parentRetention
        case childOwnership
        case conversationHold
        case deletionLease

        /// Blockers owned by a voice call, another handoff's promised keep,
        /// another handoff's active child load, or a deletion quarantine.
        /// These cannot be waited out and refuse a conflicting handoff immediately.
        var isHardRefusalBlocker: Bool {
            switch self {
            case .voiceCall, .parentRetention, .childOwnership, .deletionLease:
                return true
            case .lease, .generationTask, .loading, .conversationHold:
                return false
            }
        }

        /// Transient GPU/load activity that a handoff can wait (`15...300`s) to drain.
        var isTransientActiveBlocker: Bool {
            switch self {
            case .lease, .generationTask, .loading:
                return true
            case .voiceCall, .parentRetention, .childOwnership, .conversationHold, .deletionLease:
                return false
            }
        }
    }

    struct ResidentActivityEntry: Sendable, Equatable {
        let modelName: String
        let isTrex: Bool
        let source: RequestSource?
        let blockers: Set<ResidencyBlocker>
        let identity: ModelResidencyIdentity?

        /// True when no blocker (not even an idle-timer conversation hold) is present.
        var isCompletelyIdle: Bool { blockers.isEmpty }
        /// True when no active GPU/load or hard-ownership blocker is present.
        /// Conversation holds only suppress the idle timer and do not represent
        /// active GPU execution (a parent turn awaiting a child tool still holds one).
        var isIdleForHandoff: Bool {
            !hasHardRefusalBlocker && !hasTransientActiveBlocker
        }
        var hasHardRefusalBlocker: Bool {
            blockers.contains(where: \.isHardRefusalBlocker)
        }
        var hasTransientActiveBlocker: Bool {
            blockers.contains(where: \.isTransientActiveBlocker)
        }
    }

    struct ResidencyActivitySnapshot: Sendable, Equatable {
        let residents: [ResidentActivityEntry]
        /// Models currently mid-load (not yet resident) across vMLX and TREX.
        let loadingOnlyModels: [String]
        /// Whether `InferenceLoadCoordinator.shared.chatActive` is currently true.
        let chatGenerationActive: Bool
    }

    enum ResidencyReclaimWaitResult: Sendable, Equatable {
        case reclaimable
        case timedOut(blockingModels: [String])
        case hardBlocked(blockersByModel: [String: Set<ResidencyBlocker>])
    }

    struct IdleReclaimResult: Sendable, Equatable {
        var unloadedModels: [String]
        var skippedNotResident: [String]
        var blockedModels: [String: Set<ResidencyBlocker>]

        var allClear: Bool { blockedModels.isEmpty }
    }

    struct HandoffRestoreBlockedError: Error, LocalizedError, Sendable, Equatable {
        let requestedModel: String
        let protectedResident: String

        var errorDescription: String? {
            "Restore of '\(requestedModel)' was blocked because resident model "
                + "'\(protectedResident)' is not owned by this handoff."
        }
    }

    /// Short-lived claim held while a request resolves or loads a model and
    /// publishes its ordinary `ModelLease`. Deletion closes the matching
    /// identity gate before waiting for these claims to drain, which closes
    /// the load-between-unload-and-unlink race without changing residency
    /// ownership semantics.
    struct ModelDeletionAccessLease: Sendable {
        fileprivate let id: UUID
    }

    struct ModelDeletionProtectionSnapshot: Sendable, Equatable {
        let isDeleting: Bool
        let activeModelUses: Int
        let blockedModelUses: Int
        let blockedDeletionRequests: Int
        let drainingDeletionRequests: Int

        init(
            isDeleting: Bool,
            activeModelUses: Int,
            blockedModelUses: Int,
            blockedDeletionRequests: Int = 0,
            drainingDeletionRequests: Int = 0
        ) {
            self.isDeleting = isDeleting
            self.activeModelUses = activeModelUses
            self.blockedModelUses = blockedModelUses
            self.blockedDeletionRequests = blockedDeletionRequests
            self.drainingDeletionRequests = drainingDeletionRequests
        }
    }

    struct LoadRefusedError: Error, LocalizedError, Sendable {
        let modelName: String
        let message: String

        var errorDescription: String? { message }
    }

    /// The selected Memory Safety mode resolved a load budget this model's
    /// estimated working set does not fit, so the load stopped before any
    /// MLX allocation.
    struct MemorySafetyLoadRefusal: Error, LocalizedError, Sendable, Equatable {
        let modelName: String
        let estimatedWorkingSetBytes: UInt64?
        let loadBudgetBytes: UInt64?
        let issues: [String]

        var errorDescription: String? {
            "Memory Safety refused to load \(modelName). \(issues.joined(separator: "; ")) "
                + "Increase the selected budget or choose Safe Auto / No Automatic Limits in Server → Memory & Power → Memory Safety, then retry."
        }
    }

    struct ModelCacheSummary: Sendable {
        let name: String
        let bytes: Int64
        let isCurrent: Bool
        let draftStrategyDescription: String?
        let nativeMTPDepth: Int?
        /// Positions the DFlash 2 drafter emits per forward — the depth that
        /// actually ran. `DraftStrategy.dflash2` carries only the REQUESTED
        /// value (`nil` = use the checkpoint's own), so the strategy alone
        /// cannot say what the runtime settled on.
        let dflash2BlockSize: Int?
        let nativeMTPStatus: String?
        let nativeMTPReason: String?
        let cacheStats: CacheCoordinatorStatsSnapshot?
        let cacheTopology: ModelCacheTopologySnapshot?
        /// Exact coordinator settings captured by this resident model. These
        /// remain intentionally separate from the currently saved settings:
        /// a model loaded before a settings edit can otherwise make a newly
        /// saved cap look live when it is not.
        let activeCachePolicy: ActiveCachePolicy?
        /// Defaults belonging to the weights actually loaded, not a short-name
        /// catalog lookup that may become ambiguous when another org is imported.
        var generationDefaults: LocalGenerationDefaults.Defaults = .empty
        var cacheDiskDirectory: URL? = nil
        var residentRAMStats: ResidentRAMStats? = nil
        var engineLabel: String? = nil
    }

    struct ResidentRAMStats: Equatable, Sendable {
        let entries: Int
        let bytes: Int
        let hits: Int
        let budgetBytes: Int
    }

    struct ActiveCachePolicy: Equatable, Sendable {
        let maxKVSize: Int?
        let longPromptMultiplier: Double
        let pagedRAMEnabled: Bool
        let diskL2Enabled: Bool
        let diskL2MaxGB: Double
    }

    /// By-WEIGHT MTP capability for a model that is still loading, so the MTP
    /// detector + depth controls appear immediately instead of only after
    /// warmup resolves (`cachedModelSummaries`).
    ///
    /// `bundleHasMTP` is intentionally NOT derived from config.json: configs
    /// lie — Qwen3.8-Flash-Next JANG_1L ships no `mtp` config field, and a 27B
    /// bundle wrote 31 `mtp.*` tensors its index.json omitted.
    /// `MTPBundleInspector.inspect` reads the safetensors index UNIONED with
    /// shard headers, so the signal is the actual weights.
    ///
    /// `isTargetMTPFamily` uses the engine's launch-policy architecture registry.
    /// Tensor evidence alone cannot enable a head the runtime cannot execute.
    struct LoadingModelMTPStatus: Sendable, Equatable {
        let name: String
        let bundleHasMTP: Bool
        let isTargetMTPFamily: Bool
        /// The bundle's tuning artifact blocks MTP (`blocked` or
        /// `manual_blocked`). Surfaced so the EARLY depth controls never offer
        /// depths the engine will refuse — the resident-summary blocked set
        /// only covers loaded models, so without this the whole warmup window
        /// would show a lying control.
        let isBlocked: Bool
        let measuredFamilyAutoDepth: Int?
        var bundledDFlash2 = false
        /// Dedicated `dflash2/` directory (distinct from `dspark/`), prioritized over inline/bundled DSpark.
        var bundledDedicatedDFlash2 = false
        var selectedDFlash2 = false
        /// A `uno/` self-speculation adapter in the bundle that fits it (validated by the engine).
        var bundledUno = false
        /// DeepSeek V4.1 / ERNIE 5.5 / MiniMax-M3.1 / Inkling store their speculative head in `dspark/` or inline.
        var bundledDSpark = false
        /// Hy4-flash ships its inline DFly 2 drafter under `model.dfly_layers.*` in the main shards.
        var bundledDFly2 = false
        var hasCompatibleDrafter: Bool {
            bundledDedicatedDFlash2 || bundledDFlash2 || selectedDFlash2 || bundledUno || bundledDSpark || bundledDFly2
        }
        var speculationAvailable: Bool { hasCompatibleDrafter || (bundleHasMTP && isTargetMTPFamily) }
        var speculationBlocked: Bool { !hasCompatibleDrafter && isBlocked }
        var familyDefaultOn: Bool { hasCompatibleDrafter || (bundleHasMTP && measuredFamilyAutoDepth != nil && !isBlocked) }
        var speculationMethodBadge: String? {
            if selectedDFlash2 || bundledDedicatedDFlash2 { return "DFlash 2" }
            if bundledDFly2 { return "DFly 2" }
            if bundledDSpark { return "DSpark" }
            if bundledUno { return "Uno" }
            if bundledDFlash2 { return "DFlash 2" }
            if bundleHasMTP && isTargetMTPFamily { return "Native MTP" }
            return nil
        }
        var speculationCapabilityDescription: String {
            if selectedDFlash2 { return "Compatible selected DFlash 2 drafter detected" }
            if bundledDedicatedDFlash2 { return "Compatible bundled DFlash 2 drafter detected" }
            if bundledDFly2 { return "Bundled DFly 2 drafter detected" }
            if bundledDSpark { return "Bundled DSpark drafter detected" }
            if bundledUno { return "Bundled Uno self-speculation adapter detected" }
            if bundledDFlash2 { return "Compatible bundled DFlash 2 drafter detected" }
            if !bundleHasMTP { return "No MTP head or compatible drafter detected" }
            if isBlocked { return "MTP head detected · blocked by tuning" }
            return measuredFamilyAutoDepth.map { "MTP head detected · auto depth \($0)" } ?? "MTP head detected"
        }
        let statusLine: String
    }

    /// Names of models with an in-flight load (weights not yet resident). Cheap
    /// and actor-isolated; the weight inspection runs off-actor via
    /// ``inspectLoadingModelMTP(name:)`` so a heavy load never blocks it.
    func loadingModelNames() -> [String] {
        Set(loadingTasks.keys)
            .union(trexLoadingModels)
            .union(trexLoadingTasks.keys)
            .sorted()
    }

    /// By-weight MTP inspection for one model id. `nonisolated` + file-only I/O
    /// (config + safetensors headers, no weight load), so a caller can run it on
    /// a background task while a load holds the actor. Returns `nil` if the
    /// bundle can't be located or inspected. A non-MTP bundle correctly returns
    /// `bundleHasMTP == false`; a non-target family returns
    /// `isTargetMTPFamily == false` — no false positives on other families.
    nonisolated static func inspectLoadingModelMTP(name: String) -> LoadingModelMTPStatus? {
        guard let directory = findLocalDirectory(forModelId: name) else { return nil }
        return inspectLoadingModelMTP(name: name, directory: directory)
    }

    /// Selection already resolved the installed bundle. Inspect that exact
    /// directory rather than resolving its display name a second time, which
    /// can select a different local alias or miss an externally found bundle.
    /// Availability is tensor evidence; tuning eligibility stays a separate field.
    nonisolated static func inspectLoadingModelMTP(
        name: String, directory: URL
    ) -> LoadingModelMTPStatus? {
        var isDir: ObjCBool = false
        let isDirectory =
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir)
            && isDir.boolValue
        let status = isDirectory ? (try? MTPBundleInspector.inspect(modelDirectory: directory)) : nil
        let trexInspection = try? LocalRuntimeBackends.trexBundleInspector?.inspect(directory: directory)
        guard status != nil || trexInspection != nil else { return nil }

        let config = isDirectory ? (try? Data(contentsOf: directory.appendingPathComponent("config.json"))) : nil
        let vmlxDedicatedDFlash2 = isDirectory
            && VMLXServerRuntimeSettings().bundledDedicatedDFlash2Drafter(
                configData: config, bundleDirectory: directory) != nil
        let vmlxDFlash2 = vmlxDedicatedDFlash2
            || (isDirectory
                && VMLXServerRuntimeSettings().bundledDFlash2Drafter(
                    configData: config, bundleDirectory: directory) != nil)
        let vmlxUno = isDirectory
            && VMLXServerRuntimeSettings().bundledUnoAdapter(
                configData: config, bundleDirectory: directory) != nil
        // Use the runtime's bundle resolver, not a second architecture/name list.
        // Capability stays visible under Off; execution still follows the saved mode.
        var availabilitySettings = VMLXServerRuntimeSettings()
        availabilitySettings.mtp.mode = .familyDefault
        let bundledDSparkURL = isDirectory
            ? availabilitySettings.bundledDSparkDrafter(configData: config, bundleDirectory: directory)
            : nil
        let vmlxDFly2 = bundledDSparkURL != nil
            && VMLXServerRuntimeSettings.declaresHyV4FlashInlineDFly2Drafter(directory)
        let vmlxDSpark = bundledDSparkURL != nil && !vmlxDFly2

        let trexSpec = trexInspection?.speculation
        let trexDrafterLower = trexSpec?.bundledDrafterKind?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let trexHasDFlash2 = trexDrafterLower.contains("dflash")
        let trexHasDFly2 = trexDrafterLower.contains("dfly")
        let trexHasDSpark = trexDrafterLower.contains("dspark")
        let trexHasUno = trexDrafterLower.contains("uno")
        let trexHasNativeMTP = trexSpec?.supportsNativeMTP == true

        let bundledDedicatedDFlash2 =
            vmlxDedicatedDFlash2 || (trexHasDFlash2 && trexSpec?.bundledDrafterDirectory != nil)
        let bundledDFlash2 = vmlxDFlash2 || trexHasDFlash2
        let bundledUno = vmlxUno || trexHasUno
        let bundledDFly2 = vmlxDFly2 || trexHasDFly2
        let bundledDSpark = vmlxDSpark || (trexHasDSpark && !bundledDFly2)

        // Availability remains discoverable under Off, so re-enabling never
        // requires loading weights. The selected mode controls execution/display.
        var selectedSettings = ServerRuntimeSettingsStore.snapshot()
        selectedSettings.mtp.mode = .familyDefault
        let selectedDFlash2 = selectedSettings.resolvedDFlash2Selection(configData: config) != nil

        let bundleHasMTP = (status?.bundleHasMTP ?? false) || trexHasNativeMTP
        let isTargetFamily =
            (isDirectory && modelTypeIsMTPControlTarget(directory: directory)) || trexHasNativeMTP
        let statusLine: String = {
            if let line = status?.statusLine, !line.isEmpty {
                return line
            }
            if let kind = trexSpec?.bundledDrafterKind, !kind.isEmpty {
                return "Bundled \(kind) drafter detected (TREX)"
            }
            if trexHasNativeMTP {
                return "Native MTP head detected (TREX)"
            }
            return "No MTP head detected"
        }()

        return LoadingModelMTPStatus(
            name: name,
            bundleHasMTP: bundleHasMTP,
            isTargetMTPFamily: isTargetFamily,
            isBlocked: (status?.isExplicitlyBlocked ?? false)
                || status?.nativeMTPTuning?.manualBlocked == true,
            measuredFamilyAutoDepth: status?.measuredFamilyAutoDepth,
            bundledDFlash2: bundledDFlash2,
            bundledDedicatedDFlash2: bundledDedicatedDFlash2,
            selectedDFlash2: selectedDFlash2,
            bundledUno: bundledUno,
            bundledDSpark: bundledDSpark,
            bundledDFly2: bundledDFly2,
            statusLine: statusLine
        )
    }

    /// Share the engine's architecture policy instead of maintaining a narrower
    /// UI list. Actual head weights are checked separately by the inspector.
    nonisolated static func modelTypeIsMTPControlTarget(directory: URL) -> Bool {
        let configURL = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL) else { return false }
        return modelTypeIsMTPControlTarget(configData: data)
    }

    nonisolated static func modelTypeIsMTPControlTarget(configData: Data) -> Bool {
        NativeMTPAutoDecodePolicy.supportsModel(configData: configData)
    }

    struct LiveVoiceAudioPreencodeResult: Sendable, Equatable {
        enum Status: String, Sendable {
            case stored
            case skippedNoSamples
            case skippedUnsupportedModel
            case skippedModelNotResident
            case skippedModelUnavailable
            case failed
        }

        let status: Status
        let sampleCount: Int
        let sampleRate: Int
        let encodeMs: Int
        let message: String?
    }

    private final class SessionHolder: NSObject, @unchecked Sendable {
        let name: String
        let container: ModelContainer
        let generationDefaults: LocalGenerationDefaults.Defaults
        let weightsSizeBytes: Int64
        /// Identifies the *weights that are actually loaded*, so a prefix-cache
        /// entry cannot outlive them. See `weightsFingerprint(for:)`.
        let weightsFingerprint: String
        let isVLM: Bool
        /// The loaded speculative strategy. `var` only for compatible speculative-selection changes: a Speculative Decoding
        /// change the resident graph already serves (a lazily attached DSpark drafter) updates it in place
        /// instead of reloading the weights. Mutated on the runtime actor only.
        var draftStrategy: MLXLMCommon.DraftStrategy?
        let dflash2BlockSize: Int?
        var nativeMTPStatus: String?
        var nativeMTPReason: String?
        var nativeMTPAdmission: NativeMTPAdmission
        /// The MTP settings this holder's graph serves (`AgentSpeculationPolicy.requiresPreparation` compares a
        /// request's selection against it). Compatible global and per-request changes record a kept,
        /// non-Off selection here so the next request does not reload the graph it just kept.
        var preparedMTP: VMLXServerMTPSettings
        /// What the load contained (`SpeculativeLoadFacts`) and where from: lets a later Speculative Decoding
        /// change be judged against this bundle's own launch plan.
        var speculativeLoadFacts: SpeculativeLoadFacts?
        let modelDirectory: URL?
        /// Numeric allocator-cache cap resolved from the user-visible
        /// memory-safety plan used for this exact load. `nil` means no numeric
        /// cap; the decode-path-specific admitted-ceiling requirement is
        /// tracked separately
        /// so ordinary models still use Osaurus's dynamic reuse heuristic.
        let allocatorCacheLimitBytes: Int?
        /// The same per-model working set and process budget used at admission.
        /// Freed buffers consume the remaining budget, not an additional allowance.
        let admittedWorkingSetBytes: UInt64?
        let admittedLoadBudgetBytes: UInt64?
        /// Load-time plain-affine DSV4 fact. Native MTP is deliberately not
        /// frozen here because MTP Off/Auto/manual depth is request-scoped.
        /// Both paths may temporarily use the admitted allocator ceiling while
        /// a generation is active; neither may retain it between requests.
        let requiresAdmittedMLXAllocatorCeiling: Bool
        var cacheTopology: ModelCacheTopologySnapshot?
        /// Saved cache contract used to create this holder's coordinator.
        /// Notices must not replay its old quota after a settings change.
        var cacheSettings: VMLXServerCacheSettings?
        /// Per-agent RAM cache override active when this holder's coordinator was installed.
        var keepCacheInRAMOverride: Bool?
        /// The coarse kind of volume the bundle was loaded from
        /// (`HandledGPUFailureReport.volumeKind(of:)`): attached to a
        /// handled GPU failure so a slow restore on a removable or external
        /// volume can be told from one on the internal SSD. Never the path.
        let modelVolumeKind: String?
        init(
            name: String,
            container: ModelContainer,
            generationDefaults: LocalGenerationDefaults.Defaults,
            weightsSizeBytes: Int64,
            weightsFingerprint: String,
            isVLM: Bool = false,
            draftStrategy: MLXLMCommon.DraftStrategy? = nil,
            dflash2BlockSize: Int? = nil,
            nativeMTPStatus: String? = nil,
            nativeMTPReason: String? = nil,
            nativeMTPAdmission: NativeMTPAdmission = .init(),
            preparedMTP: VMLXServerMTPSettings = .init(),
            allocatorCacheLimitBytes: Int? = nil,
            admittedWorkingSetBytes: UInt64? = nil,
            admittedLoadBudgetBytes: UInt64? = nil,
            requiresAdmittedMLXAllocatorCeiling: Bool = false,
            modelVolumeKind: String? = nil,
            speculativeLoadFacts: SpeculativeLoadFacts? = nil,
            modelDirectory: URL? = nil
        ) {
            self.name = name
            self.container = container
            self.modelVolumeKind = modelVolumeKind
            self.generationDefaults = generationDefaults
            self.weightsSizeBytes = weightsSizeBytes
            self.weightsFingerprint = weightsFingerprint
            self.isVLM = isVLM
            self.draftStrategy = draftStrategy
            self.dflash2BlockSize = dflash2BlockSize
            self.nativeMTPStatus = nativeMTPStatus
            self.nativeMTPReason = nativeMTPReason
            self.nativeMTPAdmission = nativeMTPAdmission
            self.preparedMTP = preparedMTP
            self.allocatorCacheLimitBytes = allocatorCacheLimitBytes
            self.admittedWorkingSetBytes = admittedWorkingSetBytes
            self.admittedLoadBudgetBytes = admittedLoadBudgetBytes
            self.requiresAdmittedMLXAllocatorCeiling = requiresAdmittedMLXAllocatorCeiling
            self.speculativeLoadFacts = speculativeLoadFacts
            self.modelDirectory = modelDirectory
        }
    }

    /// `DFlash2TokenIterator` guards `effectiveBlockSize >= 2` and throws
    /// `blockSizeTooSmall` below it. Mirrored here so an unusable width is
    /// dropped at resolve time instead of failing every request.
    static let dflash2MinimumBlockSize = 2

    private struct NativeMTPLaunchPlan: Sendable {
        let loadConfiguration: LoadConfiguration
        let draftStrategy: MLXLMCommon.DraftStrategy?
        /// Effective DFlash 2 block width, resolved here from the same two
        /// inputs `DFlash2TokenIterator` uses (`requestedBlockSize ??
        /// config.blockSize`) so the readout cannot disagree with the run.
        var dflash2BlockSize: Int? = nil
        let statusLine: String?
        let reason: String
        let memorySafetySummary: String
        var admission: NativeMTPAdmission = .init()
    }

    /// Sendable wrapper around an immutable snapshot of chat messages.
    ///
    /// `MLXLMCommon.Chat.Message` is not `Sendable`, but our use only ever
    /// reads the array from inside one downstream `@Sendable` closure (the
    /// adapter's `buildChat` callback). A class-typed heap box lets us
    /// capture the snapshot in the closure without tripping the Sendable
    /// diagnostic, which would otherwise produce a perpetual warning at the
    /// `buildChat` definition site.
    private final class ChatMessageBox: @unchecked Sendable {
        let messages: [MLXLMCommon.Chat.Message]
        init(_ messages: [MLXLMCommon.Chat.Message]) { self.messages = messages }
    }

    // MARK: - Singleton

    static let shared = ModelRuntime()

    // MARK: - State

    private var modelCache: [String: SessionHolder] = [:]
    /// Names of models currently resident on the optional TREX backend, kept
    /// mirrored on `ModelRuntime` so synchronous residency queries and strict
    /// single-model eviction see both backends without double-allocating GPU RAM.
    private var trexResidentModels: Set<String> = []
    /// Actual GPU/RAM resident weight bytes for models resident on TREX, kept
    /// mirrored so synchronous RAM feasibility and budget queries see both backends.
    private var trexResidentWeights: [String: Int64] = [:]
    /// Per-agent `keepCacheInRAM` override currently active on each TREX resident,
    /// mirroring `SessionHolder.keepCacheInRAMOverride` for `ChatResidencyHandoff`.
    private var trexKeepCacheInRAMOverride: [String: Bool] = [:]
    /// Per-agent TREX routed-expert SSD offload override currently active on each
    /// TREX resident, preserved across background/auxiliary requests and handoffs.
    private var trexExpertOffloadOverride: [String: TrexExpertOffloadOverride] = [:]
    /// Names of models currently performing a cold load on TREX.
    private var trexLoadingModels: Set<String> = []
    private struct TrexLoadingTaskRecord {
        let id: UInt64
        let task: Task<LocalLoadedModelInfo, Error>
        let childOwnershipToken: ModelResidencyOwnershipToken?
        let parentRetention: ParentResidencyRetention?
    }
    private var trexLoadingTasks: [String: TrexLoadingTaskRecord] = [:]

    private func isResidentInRuntime(_ name: String) -> Bool {
        modelCache[name] != nil || trexResidentModels.contains(name)
    }

    private var allResidentModelNames: Set<String> {
        Set(modelCache.keys).union(trexResidentModels)
    }
    /// Reading MLX's allocator initializes Metal, which aborts the process
    /// where no metallib is bundled; its cache is empty until a model loads.
    private var hasLoadedModel = false
    /// Serializes graph preparation, not generation. Same-model batching resumes after lease acquisition.
    private var preparationGates: [String: MLXBatchAdapter.SoloGenerationGate] = [:]
    private struct LoadingTaskRecord {
        let id: UInt64
        let task: Task<SessionHolder, Error>
        /// Captured only by the caller that registered this cold load. Written
        /// to resident metadata only after `finishLoadedContainer` publishes
        /// the holder successfully.
        let childOwnershipToken: ModelResidencyOwnershipToken?
        let parentRetention: ParentResidencyRetention?
    }

    private var loadingTasks: [String: LoadingTaskRecord] = [:]
    private var supersededLoadingTaskIDs = Set<UInt64>()
    private var nextLoadingTaskID: UInt64 = 0

    private struct ResidentMetadata: Sendable, Equatable {
        let identity: ModelResidencyIdentity
        var childOwnershipToken: ModelResidencyOwnershipToken?
    }
    private var residentMetadata: [String: ResidentMetadata] = [:]
    private var parentRetentions = ParentResidencyRetentions()
    /// Models a running conversation loop generates with (`ConversationResidencyHold`): no idle timer runs for them
    /// until the loop exits.
    private var conversationHolds = ConversationResidencyHolds()
    /// Serializes teardown of one exact published generation. Without this,
    /// two actor-reentrant unload calls can both pass an identity check, then
    /// one can remove/reload the name while the other is suspended draining a
    /// lease and the stale caller can tear down the replacement (ABA).
    private var residencyUnloadClaims: [String: UUID] = [:]
    /// Callers that arrive while the same exact teardown is already active
    /// join it. Returning immediately would let destructive consumers unlink
    /// weights while the first caller was still draining the resident model.
    private var residencyUnloadWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Canonical model deletion quarantine. Each lease is indexed by both the
    /// stable model id and picker/runtime name (plus their final path
    /// components), so the download catalog and generation APIs converge on
    /// the same identity even when one surface carries a full repo id.
    private var modelDeletionClaims: [String: UUID] = [:]
    private var modelDeletionLeaseKeys: [UUID: Set<String>] = [:]
    private var modelDeletionAccessLeases: [UUID: [String]] = [:]
    private var modelDeletionAccessCounts: [String: Int] = [:]

    private enum ModelDeletionWaitSignal: Sendable, Equatable {
        case released
        case cancelled
    }

    private enum ModelDeletionWaitKind: Sendable {
        case access(UUID)
        case lease(UUID)
        case drain(UUID)
    }

    private struct ModelDeletionWaiter {
        let id: UUID
        let continuation: CheckedContinuation<ModelDeletionWaitSignal, Never>
    }

    private enum ModelDeletionWaiterState {
        case registering(ModelDeletionWaitKind)
        case registered(ModelDeletionWaitKind)
        case cancelledBeforeRegistration(ModelDeletionWaitKind)
        case resolved
    }

    private var modelDeletionAccessWaiters: [UUID: [ModelDeletionWaiter]] = [:]
    private var modelDeletionLeaseWaiters: [UUID: [ModelDeletionWaiter]] = [:]
    private var modelDeletionDrainWaiters: [UUID: [ModelDeletionWaiter]] = [:]
    private var modelDeletionWaiterStates: [UUID: ModelDeletionWaiterState] = [:]

    /// On-disk weight bytes reserved by loads that are past the pre-load gate
    /// but not yet resident in `modelCache`, keyed by model name. The
    /// coordination loop in `loadContainer` only serializes loads that have
    /// already registered a `loadingTasks` record — but the expensive pre-load
    /// awaits (`ensureComplete`, JANGTQ sidecar, flexible-budget eviction) run
    /// BEFORE registration. Two cold loads of different models can therefore
    /// both clear the `while` loop, suspend on those awaits, and reach
    /// `checkRAMFeasibility` each seeing only `modelCache` (blind to the other
    /// in-flight materialization) → double the unified-memory footprint → OOM.
    /// Recording the reservation the instant the weight size is known — and
    /// counting it in the feasibility gate — closes that window without a
    /// global cold-load lock.
    private var inflightLoadWeights: [String: Int64] = [:]

    /// Process-wide cold-load slot. `loadingTasks` coalesces callers only
    /// after a load task is registered, but model discovery, JANG shape walks,
    /// sidecar checks, and vmlx container materialization all perform async
    /// work before/around that registration. Separate cold loads can otherwise
    /// enter MLX/Metal setup concurrently and trip native command-buffer
    /// assertions before Swift can throw. Hot cache hits bypass this slot.
    private var coldLoadActive = false
    /// FIFO cold-load waiters, keyed so a cancelled waiter can be removed
    /// and resumed with `CancellationError` immediately: Stop must unlock a
    /// queued load's caller even while another model's cold load (possibly
    /// wedged in native code) still holds the slot.
    private var coldLoadWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var currentModelName: String?
    private var cachedConfig: RuntimeConfig?
    /// Monotonic sequence for every published residency-set mutation. Direct
    /// queries return the latest value, allowing MainActor consumers to reject
    /// delayed/duplicate NotificationCenter delivery deterministically.
    private var residencyLedger = ModelRuntimeResidencyLedger()

    /// Runtime-owned idle-policy identities. `pending` means the residency
    /// manager may still fire; `inFlight` means the decision already won the
    /// actor race and entered teardown. A real request invalidates the former;
    /// focus only observes residency and leaves its deadline intact.
    private var nextIdleResidencyDecisionID: UInt64 = 0
    private var idleResidencyPolicyRevision: UInt64 = 0
    private var pendingIdleResidencyDecisions: [String: UInt64] = [:]
    private var inFlightIdleResidencyDecisions: [String: UInt64] = [:]
    /// Once an idle teardown passes its final pre-destructive decision check,
    /// new use waits for that exact teardown to finish and then reloads. Before
    /// this point, new use cancels the in-flight decision and the teardown
    /// exits without touching the engine or container.
    private struct IdleResidencyTeardown {
        let decisionID: UInt64
        let task: Task<Void, Never>
    }
    private var committedIdleResidencyDecisions: [String: UInt64] = [:]
    private var idleResidencyTeardowns: [String: IdleResidencyTeardown] = [:]
    private var isClearingAllResidency = false

    /// Result of the most recent pre-load RAM feasibility check. Surfaced via
    /// `lastRAMFeasibilitySnapshot()` so `/health` and the model picker can
    /// show why a load was flagged as tight without re-scanning.
    private var lastRAMFeasibility: RAMFeasibility?

    /// Exact bundle-aware Memory Safety result for the most recent cold load
    /// attempt, including refused attempts.
    private var lastMemorySafetyLoadDecision: MemorySafetyLoadDecision?

    /// Every in-flight generation wrapper task, keyed by a monotonic id.
    /// `ModelLease` is the authoritative "is anyone still using the model"
    /// signal; these records exist so shutdown / same-model unload can
    /// defensively cancel tasks that were cancelled mid-setup before their
    /// lease became visible. Tracking *all* concurrent streams (not just the
    /// most recent) means quit can cancel every in-flight request directly
    /// instead of relying solely on the lease drain.
    private struct ActiveGenerationRecord {
        let modelName: String
        let task: Task<Void, Never>
    }
    private var activeGenerationTasks: [UInt64: ActiveGenerationRecord] = [:]
    private var nextGenerationTaskID: UInt64 = 0
    /// Request ownership for in-flight generations whose resolved decode path needs the
    /// admitted MLX freed-buffer ceiling. The ceiling is request-scoped: a
    /// long-lived app must not retain up to the full RAM-admission budget after
    /// the request ends.
    private var generationAllocatorWindows = ModelRuntimeGenerationAllocatorWindows()

    /// Last request source (chat UI / HTTP API / plugin / P2P) that generated
    /// against each resident model. Read by the chat-window-close path so it
    /// only accelerates idle unload of chat-sourced models — a model kept warm
    /// by API clients must not have its residency shortened when an unrelated
    /// chat window closes. `nil` (never generated — e.g. a warm preload) is
    /// treated as chat-sourced, since preloads are chat-driven.
    private var lastUseSource: [String: RequestSource] = [:]
    /// Why each model last left memory; cleared when it loads again. Read by
    /// the next cold load to label its reply row.
    private var unloadCauses: [String: ModelUnloadCause] = [:]
    /// Models whose pending idle unload a chat-window close shortened (or
    /// resolved to immediate), so that unload reads as window closed.
    private var chatCloseReleases: Set<String> = []
    /// When each model last served a turn of the owner's phone call
    /// (`ChatExecutionContext.isVoiceCall`), or was warmed for one: kept
    /// loaded a while longer, as the phone speaks each reply before the next
    /// turn comes (see `voiceCallIdleResidency`). By time rather than by the
    /// latest generation, so a title, memory or Mac chat generation on the
    /// same model mid-call doesn't drop it back to the short wait.
    private var voiceCallTurnAt: [String: Date] = [:]

    /// Whether `modelName` served a call turn recently enough to still be on
    /// that call: within one call residency of the turn.
    private func isOnVoiceCall(_ modelName: String) -> Bool {
        guard let last = voiceCallTurnAt[modelName] else { return false }
        return Date().timeIntervalSince(last) < TimeInterval(Self.voiceCallResidencySeconds)
    }

    /// Grace period applied when the last chat window referencing a model
    /// closes. Zero: closing the chat evicts the model immediately — the
    /// user closed the surface that was using it, and holding gigabytes of
    /// unified memory "in case they reopen" costs more than a reload. The
    /// unload still runs through the residency manager's fire-time guards
    /// (lease count, reopen re-check), so an in-flight generation or an
    /// instant reopen keeps the model resident.
    static let chatCloseUnloadGraceSeconds: TimeInterval = 0

    private init() {
        NotificationCenter.default.addObserver(
            forName: LocalRuntimeBackendStore.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.handleLocalRuntimeBackendSettingsChanged()
            }
        }
    }

    /// Reacts to `LocalRuntimeBackendStore.didChangeNotification` (engine switches
    /// between vMLX and TREX, or TREX load option changes) by unloading resident
    /// models and cancelling in-flight loads whose resolved engine or weight-level
    /// TREX signature changed.
    private func handleLocalRuntimeBackendSettingsChanged() async {
        guard !allResidentModelNames.isEmpty
            || !loadingTasks.isEmpty
            || !trexLoadingTasks.isEmpty
            || !trexLoadingModels.isEmpty
        else { return }
        let backendSettings = LocalRuntimeBackendStore.shared.settings()
        let runtimeSettings = ServerRuntimeSettingsStore.snapshot()

        // Cancel in-flight vMLX loads whose resolved engine moved to TREX.
        let vmlxLoadsToCancel = loadingTasks.filter { name, _ in
            let modelId = ModelManager.findInstalledModelFromCache(named: name)?.id ?? name
            let engine = LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: name
            )
            return engine == .trex
        }
        if !vmlxLoadsToCancel.isEmpty {
            await cancelAndDrainLoadingTasks(vmlxLoadsToCancel.map { ($0.key, $0.value) })
        }

        // Cancel in-flight TREX loads whose resolved engine moved to vMLX, or
        // whose TREX settings changed.
        let trexLoadingNames = Set(trexLoadingTasks.keys).union(trexLoadingModels)
        for name in trexLoadingNames.sorted() {
            if let record = trexLoadingTasks[name] {
                await cancelAndDrainTrexLoadingTask(name: name, record: record)
            } else {
                trexLoadingModels.remove(name)
                await LocalRuntimeBackends.trexText?.cancel(modelName: name)
            }
        }

        // Unload vMLX residents whose resolved engine moved to TREX.
        for name in Array(modelCache.keys) {
            let modelId = ModelManager.findInstalledModelFromCache(named: name)?.id ?? name
            let engine = LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: name
            )
            if engine == .trex {
                _ = await unload(name: name, reason: .settingsClear, cause: .settings)
            }
        }

        // Unload TREX residents whose resolved engine moved to vMLX, or whose
        // TREX load options require reloading weights.
        var stillTrex = Set<String>()
        for name in Array(trexResidentModels) {
            let modelId = ModelManager.findInstalledModelFromCache(named: name)?.id ?? name
            let engine = LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: name
            )
            if engine != .trex {
                _ = await unload(name: name, reason: .settingsClear, cause: .settings)
            } else {
                stillTrex.insert(name)
            }
        }

        if !stillTrex.isEmpty, let trex = LocalRuntimeBackends.trexText {
            let specEnabled = runtimeSettings.mtp.mode != .off && backendSettings.trexSpeculation != .off
            let specDepth: Int? =
                (specEnabled && runtimeSettings.mtp.mode == .forceOn)
                ? runtimeSettings.mtp.explicitDepth
                : nil
            let toReload = await trex.modelsRequiringReloadForBackendSettingsChange(
                backendSettings: backendSettings,
                speculationEnabled: specEnabled,
                draftPath: runtimeSettings.mtp.dflash2DrafterPath,
                specDepth: specDepth
            )
            for name in toReload where stillTrex.contains(name) {
                _ = await unload(name: name, reason: .settingsClear, cause: .settings)
            }
        }
    }

    // MARK: - Public API

    /// True iff `name` is currently held resident on vMLX or TREX. Lets
    /// background callers skip work that would otherwise trigger a heavy cold load.
    func isResident(name: String) -> Bool {
        residentKey(matching: name) != nil
    }

    /// Models currently held resident across vMLX and TREX. Background callers
    /// that can run against *any* model (voice-transcript cleanup, for one) use
    /// this to pick the one already in memory instead of an arbitrary installed
    /// model, which under the strict single-model policy would evict whatever
    /// the user is chatting with.
    func residentModelNames() -> [String] {
        allResidentModelNames.sorted()
    }

    /// Current typed snapshot without changing residency.
    func residencySnapshot() -> ModelRuntimeResidencySnapshot {
        currentResidencySnapshot()
    }

    /// Focus only refreshes the residency dot. It must not cancel an idle
    /// deadline: focus has no matching lease release to re-arm that deadline.
    func chatActivationResidencySnapshot(
        selectedModel: String?
    ) async -> ModelRuntimeChatActivationResidencySnapshot {
        guard let selectedModel, !selectedModel.isEmpty else {
            return ModelRuntimeChatActivationResidencySnapshot(
                residency: currentResidencySnapshot(),
                recoverableIdleDecisionID: nil
            )
        }

        let matchingName = matchingRuntimeModelName(selectedModel)
        let recoverableDecision = matchingName.flatMap {
            inFlightIdleResidencyDecisions[$0]
        }

        return ModelRuntimeChatActivationResidencySnapshot(
            residency: currentResidencySnapshot(),
            recoverableIdleDecisionID: recoverableDecision
        )
    }

    /// Hold an exclusive quarantine for one canonical model identity while a
    /// destructive catalog operation runs. New loads and generation setup
    /// wait behind the quarantine; setup that won the actor race first drains
    /// before `operation` starts. The actor-isolated `defer` is the single
    /// release path, including thrown filesystem/catalog failures.
    func withModelDeletionLease<T: Sendable>(
        modelID: String,
        modelName: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let lease = try await beginModelDeletionLease(
            modelID: modelID,
            modelName: modelName
        )
        defer { finishModelDeletionLease(lease) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Acquire the non-destructive side of the deletion quarantine. Callers
    /// must release this after either failing setup or publishing the normal
    /// model-use lease that protects the full generation lifetime.
    func beginModelDeletionProtectedAccess(
        modelID: String,
        modelName: String
    ) async throws -> ModelDeletionAccessLease {
        let keys = Self.modelDeletionIdentityKeys(
            modelID: modelID,
            modelName: modelName
        )
        while let deletion = activeModelDeletion(in: keys) {
            try Task.checkCancellation()
            let signal = await waitForModelDeletion(
                kind: .access(deletion)
            )
            guard signal == .released else {
                throw CancellationError()
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        for key in keys {
            modelDeletionAccessCounts[key, default: 0] += 1
        }
        let lease = ModelDeletionAccessLease(id: UUID())
        modelDeletionAccessLeases[lease.id] = keys
        return lease
    }

    func finishModelDeletionProtectedAccess(
        _ lease: ModelDeletionAccessLease
    ) {
        guard let identityKeys = modelDeletionAccessLeases.removeValue(forKey: lease.id) else {
            return
        }
        for key in identityKeys {
            guard let count = modelDeletionAccessCounts[key] else { continue }
            if count <= 1 {
                modelDeletionAccessCounts.removeValue(forKey: key)
            } else {
                modelDeletionAccessCounts[key] = count - 1
            }
        }
        resumeReadyModelDeletionDrains()
    }

    func modelDeletionProtectionSnapshot(
        modelID: String,
        modelName: String
    ) -> ModelDeletionProtectionSnapshot {
        let keys = Self.modelDeletionIdentityKeys(
            modelID: modelID,
            modelName: modelName
        )
        let deletion = activeModelDeletion(in: keys)
        return ModelDeletionProtectionSnapshot(
            isDeleting: deletion != nil,
            activeModelUses: keys.compactMap { modelDeletionAccessCounts[$0] }.max() ?? 0,
            blockedModelUses: deletion.flatMap {
                modelDeletionAccessWaiters[$0]?.count
            } ?? 0,
            blockedDeletionRequests: deletion.flatMap {
                modelDeletionLeaseWaiters[$0]?.count
            } ?? 0,
            drainingDeletionRequests: deletion.flatMap {
                modelDeletionDrainWaiters[$0]?.count
            } ?? 0
        )
    }

    private struct ModelDeletionLease {
        let id: UUID
        let identityKeys: [String]
    }

    private static func modelDeletionIdentityKeys(
        modelID: String,
        modelName: String
    ) -> [String] {
        var identities = Set<String>()
        for raw in [modelID, modelName] {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { continue }
            identities.insert(normalized)
            if let tail = normalized.split(separator: "/").last, !tail.isEmpty {
                identities.insert(String(tail))
            }
        }
        // Production callers always provide at least one identity. Keeping an
        // explicit empty sentinel makes the API fail closed for malformed
        // internal callers instead of silently bypassing the quarantine.
        if identities.isEmpty {
            identities.insert("<empty-model-identity>")
        }
        return identities.sorted()
    }

    private func activeModelDeletion(in identityKeys: [String]) -> UUID? {
        identityKeys.lazy.compactMap { self.modelDeletionClaims[$0] }.first
    }

    private func beginModelDeletionLease(
        modelID: String,
        modelName: String
    ) async throws -> ModelDeletionLease {
        let keys = Self.modelDeletionIdentityKeys(
            modelID: modelID,
            modelName: modelName
        )
        while let activeDeletion = activeModelDeletion(in: keys) {
            try Task.checkCancellation()
            let signal = await waitForModelDeletion(
                kind: .lease(activeDeletion)
            )
            guard signal == .released else {
                throw CancellationError()
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()

        let lease = ModelDeletionLease(id: UUID(), identityKeys: keys)
        modelDeletionLeaseKeys[lease.id] = Set(keys)
        for key in keys {
            modelDeletionClaims[key] = lease.id
        }

        do {
            while keys.contains(where: { (modelDeletionAccessCounts[$0] ?? 0) > 0 }) {
                try Task.checkCancellation()
                let signal = await waitForModelDeletion(
                    kind: .drain(lease.id)
                )
                guard signal == .released else {
                    throw CancellationError()
                }
                try Task.checkCancellation()
            }
            try Task.checkCancellation()
            return lease
        } catch {
            finishModelDeletionLease(lease)
            throw error
        }
    }

    private func finishModelDeletionLease(_ lease: ModelDeletionLease) {
        guard modelDeletionLeaseKeys.removeValue(forKey: lease.id) != nil else {
            return
        }
        for key in lease.identityKeys where modelDeletionClaims[key] == lease.id {
            modelDeletionClaims.removeValue(forKey: key)
        }
        resolveModelDeletionWaiters(
            kind: .access(lease.id),
            signal: .released
        )
        resolveModelDeletionWaiters(
            kind: .lease(lease.id),
            signal: .released
        )
        // A drain waiter belongs to the lease being released. If one remains
        // here, that lease can no longer authorize a destructive operation.
        resolveModelDeletionWaiters(
            kind: .drain(lease.id),
            signal: .cancelled
        )
    }

    private func resumeReadyModelDeletionDrains() {
        let ready = modelDeletionLeaseKeys.compactMap { leaseID, keys -> UUID? in
            keys.allSatisfy { (modelDeletionAccessCounts[$0] ?? 0) == 0 }
                ? leaseID
                : nil
        }
        for leaseID in ready {
            resolveModelDeletionWaiters(
                kind: .drain(leaseID),
                signal: .released
            )
        }
    }

    private func waitForModelDeletion(
        kind: ModelDeletionWaitKind
    ) async -> ModelDeletionWaitSignal {
        let waiterID = UUID()
        modelDeletionWaiterStates[waiterID] = .registering(kind)
        if Task.isCancelled {
            modelDeletionWaiterStates[waiterID] =
                .cancelledBeforeRegistration(kind)
        }

        let signal = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerModelDeletionWaiter(
                    id: waiterID,
                    kind: kind,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task {
                await self.cancelModelDeletionWaiter(id: waiterID)
            }
        }
        modelDeletionWaiterStates.removeValue(forKey: waiterID)
        return signal
    }

    private func registerModelDeletionWaiter(
        id: UUID,
        kind: ModelDeletionWaitKind,
        continuation: CheckedContinuation<ModelDeletionWaitSignal, Never>
    ) {
        switch modelDeletionWaiterStates[id] {
        case .registering:
            let waiter = ModelDeletionWaiter(
                id: id,
                continuation: continuation
            )
            appendModelDeletionWaiter(waiter, kind: kind)
            modelDeletionWaiterStates[id] = .registered(kind)
        case .cancelledBeforeRegistration:
            modelDeletionWaiterStates[id] = .resolved
            continuation.resume(returning: .cancelled)
        case .registered, .resolved, .none:
            // Registration is single-shot. If an unexpected state reaches
            // this branch, fail closed rather than park an unowned waiter.
            modelDeletionWaiterStates[id] = .resolved
            continuation.resume(returning: .cancelled)
        }
    }

    private func cancelModelDeletionWaiter(id: UUID) {
        switch modelDeletionWaiterStates[id] {
        case .registering(let kind):
            modelDeletionWaiterStates[id] =
                .cancelledBeforeRegistration(kind)
        case .registered(let kind):
            guard let waiter = removeModelDeletionWaiter(id: id, kind: kind) else {
                modelDeletionWaiterStates[id] = .resolved
                return
            }
            modelDeletionWaiterStates[id] = .resolved
            waiter.continuation.resume(returning: .cancelled)
        case .cancelledBeforeRegistration, .resolved, .none:
            return
        }
    }

    private func appendModelDeletionWaiter(
        _ waiter: ModelDeletionWaiter,
        kind: ModelDeletionWaitKind
    ) {
        switch kind {
        case .access(let owner):
            modelDeletionAccessWaiters[owner, default: []].append(waiter)
        case .lease(let owner):
            modelDeletionLeaseWaiters[owner, default: []].append(waiter)
        case .drain(let owner):
            modelDeletionDrainWaiters[owner, default: []].append(waiter)
        }
    }

    private func removeModelDeletionWaiter(
        id: UUID,
        kind: ModelDeletionWaitKind
    ) -> ModelDeletionWaiter? {
        switch kind {
        case .access(let owner):
            return removeModelDeletionWaiter(
                id: id,
                owner: owner,
                from: &modelDeletionAccessWaiters
            )
        case .lease(let owner):
            return removeModelDeletionWaiter(
                id: id,
                owner: owner,
                from: &modelDeletionLeaseWaiters
            )
        case .drain(let owner):
            return removeModelDeletionWaiter(
                id: id,
                owner: owner,
                from: &modelDeletionDrainWaiters
            )
        }
    }

    private func removeModelDeletionWaiter(
        id: UUID,
        owner: UUID,
        from queues: inout [UUID: [ModelDeletionWaiter]]
    ) -> ModelDeletionWaiter? {
        guard var waiters = queues[owner],
            let index = waiters.firstIndex(where: { $0.id == id })
        else {
            return nil
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            queues.removeValue(forKey: owner)
        } else {
            queues[owner] = waiters
        }
        return waiter
    }

    private func resolveModelDeletionWaiters(
        kind: ModelDeletionWaitKind,
        signal: ModelDeletionWaitSignal
    ) {
        let waiters: [ModelDeletionWaiter]
        switch kind {
        case .access(let owner):
            waiters = modelDeletionAccessWaiters.removeValue(forKey: owner) ?? []
        case .lease(let owner):
            waiters = modelDeletionLeaseWaiters.removeValue(forKey: owner) ?? []
        case .drain(let owner):
            waiters = modelDeletionDrainWaiters.removeValue(forKey: owner) ?? []
        }
        for waiter in waiters {
            guard case .registered? = modelDeletionWaiterStates[waiter.id] else {
                continue
            }
            modelDeletionWaiterStates[waiter.id] = .resolved
            waiter.continuation.resume(returning: signal)
        }
    }

    /// Exact live identity for `name`, accepting the same full-id/short-name
    /// aliases as model selection. Nil means that exact resident does not
    /// currently exist.
    func residencyIdentity(named name: String) -> ModelResidencyIdentity? {
        guard let key = residentKey(matching: name) else { return nil }
        return residentMetadata[key]?.identity
    }

    /// A job-lifetime hold, separate from a generation's ModelLease. Holding a
    /// ModelLease here could deadlock a cold load against budget eviction.
    func retainInvokingParent(
        named parent: String?,
        for target: String,
        source: RequestSource?
    ) throws -> ParentResidencyRetention {
        guard !isClearingAllResidency else { throw CancellationError() }
        let canonicalTarget = ModelManager.findInstalledModel(named: target)?.name ?? target
        let canonicalParent = parent.map { ModelManager.findInstalledModel(named: $0)?.name ?? $0 }
        let identity = canonicalParent.flatMap { residencyIdentity(named: $0) }
        if let identity {
            let owned =
                source.map { isResident(named: identity.modelName, ownedBy: $0) }
                ?? isChatOwnedResident(named: identity.modelName)
            guard owned, residencyUnloadClaims[identity.modelName] == nil else {
                throw ChatResidencyHandoff.HandoffError.parentNotReclaimable(identity.modelName)
            }
        }
        let lease = parentRetentions.begin(
            targetModelName: canonicalTarget,
            parentModelName: canonicalParent,
            parentIdentity: identity
        )
        genLog.info(
            "handoffRetention: begin id=\(lease.id.uuidString, privacy: .public) target=\(canonicalTarget, privacy: .public) parent=\(canonicalParent ?? "none", privacy: .public) generation=\(identity?.generation.uuidString ?? "absent", privacy: .public)"
        )
        return lease
    }

    func releaseInvokingParent(_ lease: ParentResidencyRetention) async {
        guard parentRetentions.end(lease) else { return }
        genLog.info(
            "handoffRetention: end id=\(lease.id.uuidString, privacy: .public) target=\(lease.targetModelName, privacy: .public) parent=\(lease.parentModelName ?? "none", privacy: .public)"
        )
        if let parent = lease.parentIdentity,
            residencyIdentity(named: parent.modelName) == parent
        {
            await scheduleIdleResidency(for: parent.modelName)
        }
    }

    /// Ends a conversation loop's hold (`AgentToolLoop.run` calls it when the loop exits, on every path). Each model
    /// no live loop holds anymore gets its configured idle policy now, i.e. its idle timer counts from the loop's
    /// end. A model still generating keeps its lease; that generation's end schedules it as usual.
    func releaseConversationResidencyHold(_ hold: ConversationResidencyHold) async {
        let freed = conversationHolds.release(hold)
        guard !freed.isEmpty else { return }
        genLog.info(
            "conversationHold: release id=\(String(hold.id.uuidString.prefix(8)), privacy: .public) models=\(freed.joined(separator: ","), privacy: .public)"
        )
        for name in freed {
            await scheduleIdleResidency(for: name)
        }
    }

    /// Registers the current task's conversation loop (`ConversationResidencyHoldContext.current`), if any, as
    /// holding `modelName` resident. Called at every generation start; returns the hold when one was registered.
    @discardableResult
    func registerConversationGeneration(modelName: String) -> ConversationResidencyHold? {
        guard let hold = ConversationResidencyHoldContext.current,
            conversationHolds.register(hold, model: modelName)
        else { return nil }
        return hold
    }

    /// Holds a chat turn's local model from the turn's first line. The loop's own hold covers a model only from its
    /// first generation, and the work before that (reasoning capture, folder restore, prompt and context assembly)
    /// can outlast the idle timer the previous turn started: the timer then unloaded the model under the new turn,
    /// which paid a reload and a full re-prefill. Registering the hold re-resolves the idle policy to `.never`, which
    /// drops that pending timer; an unload already committed is left to finish. Returns nil for a model that is
    /// neither resident nor installed locally. Release with `releaseConversationResidencyHold` on every exit.
    func beginTurnResidencyHold(modelName: String) async -> ConversationResidencyHold? {
        guard let name = residentKey(matching: modelName) ?? ModelManager.findInstalledModel(named: modelName)?.name
        else { return nil }
        let hold = ConversationResidencyHold()
        conversationHolds.register(hold, model: name)
        genLog.info(
            "conversationHold: turn id=\(String(hold.id.uuidString.prefix(8)), privacy: .public) model=\(name, privacy: .public)"
        )
        await scheduleIdleResidency(for: name)
        return hold
    }

    /// Test/diagnostic view: whether a running conversation loop holds `name`.
    func isHeldByConversation(_ name: String) -> Bool {
        conversationHolds.holds(name)
    }

    /// True when a live `.chat`-origin `ConversationResidencyHold` pins `modelName`.
    /// Workflow-run holds (`.workflow(runID)`) return `false` here so post-media
    /// conditional restore reloads a displaced draft LLM only when an interactive
    /// chat turn actually needs it.
    func hasLiveChatHold(for modelName: String) -> Bool {
        if conversationHolds.hasLiveChatHold(for: modelName) { return true }
        if let canonical = ModelManager.findInstalledModelFromCache(named: modelName)?.name,
            conversationHolds.hasLiveChatHold(for: canonical)
        {
            return true
        }
        return false
    }

    private static func modelNamesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
        let lTail = lhs.split(separator: "/").last.map(String.init) ?? lhs
        let rTail = rhs.split(separator: "/").last.map(String.init) ?? rhs
        let lQualified = lhs.contains("/")
        let rQualified = rhs.contains("/")
        if lQualified == rQualified { return false }
        return lTail.caseInsensitiveCompare(rTail) == .orderedSame
    }

    private func actorLocalBlockers(
        for name: String,
        liveTrexLoading: Set<String>,
        excludingConversationHold: ConversationResidencyHold?,
        excludingChildOwnershipToken: ModelResidencyOwnershipToken?
    ) -> Set<ResidencyBlocker> {
        var blockers = Set<ResidencyBlocker>()
        if activeGenerationTasks.values.contains(where: { Self.modelNamesMatch($0.modelName, name) }) {
            blockers.insert(.generationTask)
        }
        if loadingTasks.keys.contains(where: { Self.modelNamesMatch($0, name) })
            || trexLoadingTasks.keys.contains(where: { Self.modelNamesMatch($0, name) })
            || trexLoadingModels.contains(where: { Self.modelNamesMatch($0, name) })
            || liveTrexLoading.contains(where: { Self.modelNamesMatch($0, name) })
        {
            blockers.insert(.loading)
        }
        if isOnVoiceCall(name) {
            blockers.insert(.voiceCall)
        }
        if parentRetentions.holds(residentMetadata[name]?.identity) {
            blockers.insert(.parentRetention)
        }
        if let owner = residentMetadata[name]?.childOwnershipToken,
            owner != excludingChildOwnershipToken
        {
            blockers.insert(.childOwnership)
        }
        if conversationHolds.holdsMatching(name, excluding: excludingConversationHold) {
            blockers.insert(.conversationHold)
        }
        let installedID = ModelManager.findInstalledModelFromCache(named: name)?.id ?? ""
        let deletionKeys = Self.modelDeletionIdentityKeys(modelID: installedID, modelName: name)
        if activeModelDeletion(in: deletionKeys) != nil {
            blockers.insert(.deletionLease)
        }
        return blockers
    }

    /// Inspects BOTH vMLX and TREX residents plus in-flight loads, leases,
    /// active tasks, voice calls, parent retentions, handoff child ownership,
    /// conversation holds, and deletion leases.
    func residencyActivitySnapshot(
        excludingConversationHold: ConversationResidencyHold? = nil,
        excludingChildOwnershipToken: ModelResidencyOwnershipToken? = nil
    ) async -> ResidencyActivitySnapshot {
        let liveTrexResidents: Set<String>
        let liveTrexLoading: Set<String>
        if let trex = LocalRuntimeBackends.trexText {
            liveTrexResidents = Set(await trex.residentModelNames())
            liveTrexLoading = Set(await trex.loadingModelNames())
        } else {
            liveTrexResidents = []
            liveTrexLoading = []
        }
        let chatActive = await InferenceLoadCoordinator.shared.chatActive
        let allResidents = allResidentModelNames.union(liveTrexResidents).sorted()

        var leaseCounts: [String: Int] = [:]
        leaseCounts.reserveCapacity(allResidents.count)
        for name in allResidents {
            leaseCounts[name] = await ModelLease.shared.count(for: name)
        }

        // Re-check actor-local state synchronously after the lease awaits so
        // every resident entry reflects the freshest actor state.
        let currentResidents = allResidentModelNames.union(liveTrexResidents).sorted()
        var entries: [ResidentActivityEntry] = []
        entries.reserveCapacity(currentResidents.count)
        for name in currentResidents {
            var blockers = actorLocalBlockers(
                for: name,
                liveTrexLoading: liveTrexLoading,
                excludingConversationHold: excludingConversationHold,
                excludingChildOwnershipToken: excludingChildOwnershipToken
            )
            if (leaseCounts[name] ?? 0) > 0 {
                blockers.insert(.lease)
            }
            let isTrex = modelCache[name] == nil && (trexResidentModels.contains(name) || liveTrexResidents.contains(name))
            entries.append(
                ResidentActivityEntry(
                    modelName: name,
                    isTrex: isTrex,
                    source: lastUseSource[name],
                    blockers: blockers,
                    identity: residentMetadata[name]?.identity
                )
            )
        }

        let allLoading = Set(loadingTasks.keys)
            .union(trexLoadingTasks.keys)
            .union(trexLoadingModels)
            .union(liveTrexLoading)
        let residentSet = Set(currentResidents)
        let loadingOnly = allLoading.filter { loadingName in
            !residentSet.contains(where: { Self.modelNamesMatch($0, loadingName) })
        }.sorted()

        return ResidencyActivitySnapshot(
            residents: entries,
            loadingOnlyModels: loadingOnly,
            chatGenerationActive: chatActive
        )
    }

    /// Waits across BOTH `InferenceLoadCoordinator` AND `ModelLease` / active
    /// generation tasks / loading tasks until target models (or all residents
    /// when `modelNames == nil`) are reclaimable.
    ///
    /// - Defaults to clamping handoff waits to `15...300` seconds
    ///   (`clampToHandoffWindow: true`). Callers may pass `clampToHandoffWindow: false`
    ///   for explicit shorter bounds.
    /// - Immediately throws `CancellationError` on task cancellation or Stop
    ///   WITHOUT unloading anything.
    /// - Immediately returns `.hardBlocked` if any target carries a voice call,
    ///   parent retention, foreign child ownership, or deletion lease.
    func waitUntilReclaimable(
        modelNames: [String]? = nil,
        excludingConversationHold: ConversationResidencyHold? = nil,
        excludingChildOwnershipToken: ModelResidencyOwnershipToken? = nil,
        timeoutSeconds: TimeInterval = 300,
        clampToHandoffWindow: Bool = true,
        waitForChatCoordinator: Bool = true,
        cancellationRequested: (@Sendable () -> Bool)? = nil
    ) async throws -> ResidencyReclaimWaitResult {
        let effectiveTimeout: TimeInterval = clampToHandoffWindow
            ? max(15.0, min(timeoutSeconds, 300.0))
            : max(0.0, min(timeoutSeconds, 300.0))
        let deadline = Date().addingTimeInterval(effectiveTimeout)

        while true {
            try Task.checkCancellation()
            if cancellationRequested?() == true {
                throw CancellationError()
            }

            let snapshot = await residencyActivitySnapshot(
                excludingConversationHold: excludingConversationHold,
                excludingChildOwnershipToken: excludingChildOwnershipToken
            )

            let targetEntries: [ResidentActivityEntry]
            let targetLoadingOnly: [String]
            if let modelNames {
                targetEntries = snapshot.residents.filter { entry in
                    modelNames.contains(where: { Self.modelNamesMatch(entry.modelName, $0) })
                }
                targetLoadingOnly = snapshot.loadingOnlyModels.filter { loadingName in
                    modelNames.contains(where: { Self.modelNamesMatch(loadingName, $0) })
                }
            } else {
                targetEntries = snapshot.residents
                targetLoadingOnly = snapshot.loadingOnlyModels
            }

            var hardBlocked: [String: Set<ResidencyBlocker>] = [:]
            for entry in targetEntries where entry.hasHardRefusalBlocker {
                hardBlocked[entry.modelName] = entry.blockers.filter(\.isHardRefusalBlocker)
            }
            if !hardBlocked.isEmpty {
                return .hardBlocked(blockersByModel: hardBlocked)
            }

            var transientBlocking: [String] = []
            for entry in targetEntries where entry.hasTransientActiveBlocker {
                transientBlocking.append(entry.modelName)
            }
            for loadingName in targetLoadingOnly where !transientBlocking.contains(loadingName) {
                transientBlocking.append(loadingName)
            }
            if let modelNames {
                for requested in modelNames
                where !transientBlocking.contains(where: { Self.modelNamesMatch($0, requested) }) {
                    if await ModelLease.shared.count(for: requested) > 0 {
                        transientBlocking.append(requested)
                    }
                }
            }

            let chatBlocking = waitForChatCoordinator && snapshot.chatGenerationActive
            if transientBlocking.isEmpty && !chatBlocking {
                return .reclaimable
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                if chatBlocking && transientBlocking.isEmpty {
                    transientBlocking.append("chat")
                }
                return .timedOut(blockingModels: transientBlocking.sorted())
            }

            if chatBlocking {
                let sliceMs = max(20, Int(min(remaining, 0.2) * 1000))
                _ = try await InferenceLoadCoordinator.shared.waitForChatIdleThrowing(timeoutMs: sliceMs)
            } else {
                let sleepNs = UInt64(max(10_000_000, min(remaining, 0.05) * 1_000_000_000))
                try await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    /// Atomically re-checks live residents and active blockers right before
    /// unloading each model: skips models already unloaded, refuses/aborts
    /// cleanly on any model that became active (voice call, handoff, active
    /// lease, generation task, or loading), and unloads ONLY confirmed-idle
    /// models (both vMLX and TREX, NEVER calling `trex.cancel` during handoff/
    /// switch reclaim).
    func reclaimIdleResidents(
        modelNames: [String]? = nil,
        excludingConversationHold: ConversationResidencyHold? = nil,
        excludingChildOwnershipToken: ModelResidencyOwnershipToken? = nil,
        respectConversationHolds: Bool = false,
        reason: ModelRuntimeResidencyChangeReason = .handoff,
        leaseDrainTimeoutSeconds: Double = 5.0
    ) async throws -> IdleReclaimResult {
        try Task.checkCancellation()

        let liveTrexResidents: Set<String>
        if let trex = LocalRuntimeBackends.trexText {
            liveTrexResidents = Set(await trex.residentModelNames())
        } else {
            liveTrexResidents = []
        }

        var result = IdleReclaimResult(
            unloadedModels: [],
            skippedNotResident: [],
            blockedModels: [:]
        )

        let candidates: [String]
        if let modelNames {
            var resolved: [String] = []
            var seen = Set<String>()
            for requested in modelNames {
                if let key = residentKey(matching: requested)
                    ?? liveTrexResidents.first(where: { Self.modelNamesMatch($0, requested) })
                {
                    if seen.insert(key).inserted {
                        resolved.append(key)
                    }
                } else {
                    result.skippedNotResident.append(requested)
                }
            }
            candidates = resolved
        } else {
            candidates = Array(allResidentModelNames.union(liveTrexResidents)).sorted()
        }

        for key in candidates {
            try Task.checkCancellation()
            let leaseCount = await ModelLease.shared.count(for: key)
            let currentTrexLoading: Set<String>
            if let trex = LocalRuntimeBackends.trexText {
                currentTrexLoading = Set(await trex.loadingModelNames())
            } else {
                currentTrexLoading = []
            }
            // Synchronous post-await atomic recheck inside the actor before
            // committing to unload this exact resident.
            guard isResidentInRuntime(key) || liveTrexResidents.contains(key) else {
                result.skippedNotResident.append(key)
                continue
            }
            var blockers = actorLocalBlockers(
                for: key,
                liveTrexLoading: currentTrexLoading,
                excludingConversationHold: excludingConversationHold,
                excludingChildOwnershipToken: excludingChildOwnershipToken
            )
            if leaseCount > 0 {
                blockers.insert(.lease)
            }
            if !respectConversationHolds {
                blockers.remove(.conversationHold)
            }
            if residencyUnloadClaims[key] != nil {
                blockers.insert(.lease)
            }
            if !blockers.isEmpty {
                result.blockedModels[key] = blockers
                continue
            }

            let expectedIdentity = residentMetadata[key]?.identity
            let expectedOwner = residentMetadata[key]?.childOwnershipToken
            let unloaded: Bool
            if isResidentInRuntime(key) {
                unloaded = await unloadClaimed(
                    name: key,
                    leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
                    expectedIdentity: expectedIdentity,
                    expectedOwnershipToken: expectedOwner,
                    reason: reason,
                    cause: nil,
                    idleDecisionID: nil,
                    cancelActiveWork: false
                )
            } else if let trex = LocalRuntimeBackends.trexText {
                unloaded = await trex.unload(
                    modelName: key,
                    leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
                    cancelActiveWork: false
                )
            } else {
                unloaded = false
            }

            if unloaded {
                result.unloadedModels.append(key)
            } else if !isResidentInRuntime(key) {
                result.skippedNotResident.append(key)
            } else {
                result.blockedModels[key] = [.lease]
            }
        }

        return result
    }

    #if DEBUG
        /// Deterministic test seam for residency classification & reclaim tests
        /// without touching Metal/GPU weights.
        func seedSyntheticTrexResidentForTests(
            name: String,
            source: RequestSource? = .chatUI,
            childOwnershipToken: ModelResidencyOwnershipToken? = nil,
            onVoiceCall: Bool = false
        ) -> ModelResidencyIdentity {
            let identity = ModelResidencyIdentity(modelName: name, generation: UUID())
            trexResidentModels.insert(name)
            residentMetadata[name] = ResidentMetadata(
                identity: identity,
                childOwnershipToken: childOwnershipToken
            )
            if let source {
                lastUseSource[name] = source
            } else {
                lastUseSource.removeValue(forKey: name)
            }
            if onVoiceCall {
                voiceCallTurnAt[name] = Date()
            } else {
                voiceCallTurnAt.removeValue(forKey: name)
            }
            return identity
        }

        func clearSyntheticTrexResidentForTests(name: String) {
            trexResidentModels.remove(name)
            trexResidentWeights.removeValue(forKey: name)
            trexLoadingModels.remove(name)
            residentMetadata.removeValue(forKey: name)
            lastUseSource.removeValue(forKey: name)
            voiceCallTurnAt.removeValue(forKey: name)
        }
    #endif

    private func validateParentRetention(
        _ lease: ParentResidencyRetention?,
        target: String
    ) throws {
        guard let lease else { return }
        guard !isClearingAllResidency,
            lease.parentIdentity.map({ residencyUnloadClaims[$0.modelName] == nil }) ?? true
        else { throw ParentResidencyRetentionError.expiredOrChanged }
        try parentRetentions.validate(
            lease,
            targetModelName: target,
            currentParentIdentity: lease.parentModelName.flatMap { residencyIdentity(named: $0) }
        )
    }

    func isChatOwnedResident(named name: String) -> Bool {
        guard let key = residentKey(matching: name) else { return false }
        return Self.isChatOwnedResidencySource(lastUseSource[key])
    }

    /// True only when the exact resident currently belongs to the request
    /// surface driving the invoking turn. A spawned handoff uses this to
    /// reclaim its own scheduled/API/plugin parent without treating another
    /// resident from that broad source class as reclaimable.
    func isResident(named name: String, ownedBy source: RequestSource) -> Bool {
        guard let key = residentKey(matching: name) else { return false }
        if source == .chatUI {
            return Self.isChatOwnedResidencySource(lastUseSource[key])
        }
        return lastUseSource[key] == source
    }

    /// Models whose currently published residency was cold-loaded by this
    /// handoff. Sorted for deterministic cleanup and tests.
    func childOwnedResidentNames(
        by token: ModelResidencyOwnershipToken
    ) -> [String] {
        residentMetadata.compactMap { name, metadata in
            metadata.childOwnershipToken == token ? name : nil
        }.sorted()
    }

    enum ExactUnloadResult: Sendable, Equatable {
        case unloaded
        case notResident
        case identityChanged
        case notOwned
        case drainTimedOut
    }

    func keepCacheInRAMOverride(named name: String) -> Bool? {
        guard let key = residentKey(matching: name) else { return nil }
        if let holder = modelCache[key] {
            return holder.keepCacheInRAMOverride
        }
        return trexKeepCacheInRAMOverride[key]
    }

    func expertOffloadOverride(named name: String) -> TrexExpertOffloadOverride? {
        guard let key = residentKey(matching: name) else { return nil }
        return trexExpertOffloadOverride[key]
    }

    /// Unload only the exact published residency named by a parent lease.
    /// A same-name reload is protected by the generation comparison.
    func unloadExact(
        _ identity: ModelResidencyIdentity,
        leaseDrainTimeoutSeconds: Double? = nil
    ) async -> (result: ExactUnloadResult, ownershipToken: ModelResidencyOwnershipToken?) {
        guard let key = residentKey(matching: identity.modelName) else {
            return (.notResident, nil)
        }
        guard residentMetadata[key]?.identity == identity else {
            return (.identityChanged, nil)
        }
        // A delegate can itself yield to an image model. Preserve the owner of
        // this exact residency so restoring it remains part of the outer lease.
        let owner = residentMetadata[key]?.childOwnershipToken
        let unloaded = await unloadClaimed(
            name: key,
            leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
            expectedIdentity: identity,
            expectedOwnershipToken: owner
        )
        return (unloaded ? .unloaded : .drainTimedOut, unloaded ? owner : nil)
    }

    /// Unload a child model only when the currently published residency still
    /// carries this handoff's ownership token. Preexisting residents, loads
    /// initiated by another surface, and same-name reloads all fail closed.
    func unloadChildOwned(
        name: String,
        by token: ModelResidencyOwnershipToken,
        leaseDrainTimeoutSeconds: Double? = nil
    ) async -> ExactUnloadResult {
        guard let key = residentKey(matching: name) else {
            return .notResident
        }
        guard residentMetadata[key]?.childOwnershipToken == token else {
            return .notOwned
        }
        guard let identity = residentMetadata[key]?.identity else {
            return .notOwned
        }
        let unloaded = await unloadClaimed(
            name: key,
            leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
            expectedIdentity: identity,
            expectedOwnershipToken: token
        )
        guard unloaded else { return .drainTimedOut }
        return .unloaded
    }

    private func residentKey(matching requested: String) -> String? {
        if isResidentInRuntime(requested) { return requested }
        let installed = ModelManager.findInstalledModel(named: requested)
        if let canonical = installed?.name, isResidentInRuntime(canonical) {
            return canonical
        }
        let tail = requested.split(separator: "/").last.map(String.init) ?? requested
        return allResidentModelNames.first {
            $0.caseInsensitiveCompare(requested) == .orderedSame
                || $0.caseInsensitiveCompare(tail) == .orderedSame
        }
    }

    /// Warm-load an installed local model without starting generation. Used by
    /// delegated jobs that temporarily evict chat models for unified-memory
    /// headroom, then restore the prior resident set after the helper job,
    /// and by a chat that starts typing (`source: .chatUI`), so the model's
    /// residency follows that chat's window.
    func preload(
        name: String,
        intent: ModelLoadIntent = .interactive,
        restoreOwnershipToken: ModelResidencyOwnershipToken? = nil,
        restoreSource: RequestSource? = nil,
        source: RequestSource? = nil,
        keepCacheInRAM: Bool? = nil,
        expertOffload: TrexExpertOffloadOverride? = nil
    ) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "ModelRuntime",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Cannot preload an empty model name"]
            )
        }
        if intent == .background,
            await ImageGenerationService.shared.hasActiveOrPreparingLocalJob()
        {
            let refusal = ResidencyRefusedError(
                requestedModel: trimmed,
                conflict: .localMediaJobActive
            )
            genLog.info(
                "preload: refusing background load model=\(trimmed, privacy: .public) reason=\(refusal.errorDescription ?? "", privacy: .public)"
            )
            throw refusal
        }
        let deletionAccess = try await beginModelDeletionProtectedAccess(
            modelID: "",
            modelName: trimmed
        )
        defer { finishModelDeletionProtectedAccess(deletionAccess) }
        guard let found = ModelManager.findInstalledModel(named: trimmed) else {
            throw NSError(
                domain: "ModelRuntime",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Installed model not found for preload: \(trimmed)"]
            )
        }
        if let trex = resolveTrexBackend(modelId: found.id, modelName: found.name) {
            let preloadActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Osaurus TREX model preload"
            )
            defer { ProcessInfo.processInfo.endActivity(preloadActivity) }
            try await preloadOnTrex(
                trex,
                modelId: found.id,
                modelName: found.name,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken,
                source: source ?? restoreSource,
                keepCacheInRAM: keepCacheInRAM,
                expertOffload: expertOffload
            )
            return
        }
        let preloadActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Osaurus model preload"
        )
        defer { ProcessInfo.processInfo.endActivity(preloadActivity) }
        let loadedHolder = try await prepareContainer(
            id: found.id,
            name: found.name,
            intent: intent,
            restoreOwnershipToken: restoreOwnershipToken,
            keepCacheInRAM: keepCacheInRAM
        )
        // A restore preserves its prior owner (including an outer delegation). Retain the
        // exact invoking surface from its lease, but never steal a resident
        // that another request has already used while this load suspended.
        if intent == .handoffRestore, let restoreSource,
            modelCache[found.name] === loadedHolder,
            residentMetadata[found.name]?.childOwnershipToken == ModelResidencyOwnershipContext.childOwnershipToken,
            lastUseSource[found.name] == nil
        {
            lastUseSource[found.name] = restoreSource
        }
        if let source, intent != .handoffRestore, modelCache[found.name] === loadedHolder,
            lastUseSource[found.name] == nil
        {
            lastUseSource[found.name] = source
        }
        // A preload never acquires a generation lease, so without arming the
        // idle timer here the model would stay resident FOREVER if no
        // generation ever follows (the timer is otherwise only scheduled on
        // lease release). Any subsequent generation's `markActive` cancels
        // this timer and its release re-arms the policy normally.
        if await ModelLease.shared.count(for: found.name) == 0 {
            await scheduleIdleResidency(for: found.name)
        }
    }

    /// Whether a generation on `name` would load an installed local model
    /// first: a phone run says so on its stream while it waits.
    func needsLoad(_ name: String) -> Bool {
        // Resident under any name the generation would find it by (the
        // requested one, the canonical one, or a case or repo-tail match).
        if residentKey(matching: name) != nil { return false }
        return ModelManager.findInstalledModel(named: name) != nil
    }

    /// Loads a local model as the owner's phone call connects (`POST
    /// /agents/{id}/warm`, MOBILE_PROTOCOL §6.5), so the first turn doesn't
    /// wait on it, and keeps it as a call's turn does. Whether it was loaded
    /// already; nil for a name that is no installed local model (a cloud one).
    func warmForVoiceCall(name: String) async throws -> Bool? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let found = ModelManager.findInstalledModel(named: trimmed) else { return nil }
        let already = isResidentInRuntime(found.name)
        voiceCallTurnAt[found.name] = Date()
        try await preload(name: found.name)
        return already
    }

    /// Best-effort MLX freed-buffer pool trim under OS memory pressure.
    ///
    /// Skipped while any generation is in flight — the pool is being actively
    /// reused, and the exclusive teardown gate would block behind the stream
    /// anyway. This only returns already-freed buffers to the allocator; it
    /// never touches resident weights or KV state.
    func trimFreedBufferCacheUnderMemoryPressure() async {
        _ = await trimFreedBufferCache(reason: "memory-pressure")
        if let trex = LocalRuntimeBackends.trexText {
            _ = await trex.evictRamForPressure(targetFreeBytes: nil)
        }
    }

    /// A parsed spawn tool can reach admission while its parent's engine
    /// tail still owns the GPU gate. Wait for that drain only when the fresh
    /// admission estimate has already refused the child. Pressure callbacks
    /// retain their nonblocking behavior while generations are active.
    func reclaimMemoryForSubagentAdmission() async -> Bool {
        var trexReclaimed: UInt64 = 0
        if let trex = LocalRuntimeBackends.trexText {
            trexReclaimed = await trex.evictRamForPressure(targetFreeBytes: nil)
        }
        let mlxReclaimed = await trimFreedBufferCache(
            reason: "subagent-admission",
            waitForGenerationDrain: true
        )
        return !Task.isCancelled && (mlxReclaimed || trexReclaimed > 0)
    }

    struct MemoryReclaimResult: Sendable, Equatable {
        var unloadedModels: [String]
        /// Host available memory gained, from samples taken before and after.
        var freedBytes: Int64?

        var summary: String {
            let freed = freedBytes.flatMap { $0 > 0 ? $0 : nil }.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory)
            }
            switch (unloadedModels.isEmpty, freed) {
            case (false, let freed?):
                return String(
                    format: L("Unloaded %@ and freed %@. Trying again…"), unloadedModels.joined(separator: ", "), freed)
            case (false, nil):
                return String(format: L("Unloaded %@. Trying again…"), unloadedModels.joined(separator: ", "))
            case (true, let freed?):
                return String(format: L("Freed %@ of cached memory. Trying again…"), freed)
            case (true, nil):
                return L("Released cached memory. Trying again…")
            }
        }
    }

    /// Resident models no running conversation or lease is using: what Free
    /// Up Memory would unload, keeping the resident copy of `keeping`.
    func unusedResidentModelNames(keeping requested: String? = nil) async -> [String] {
        let kept = requested.flatMap(residentKey(matching:))
        var names: [String] = []
        for name in allResidentModelNames.sorted() where name != kept {
            guard !conversationHolds.holds(name), await ModelLease.shared.count(for: name) == 0 else { continue }
            names.append(name)
        }
        return names
    }

    /// The bytes the allocator and TREX RAM prefix cache hold for reuse that a
    /// pressure trim would return.
    func reclaimableCacheBytes() async -> Int {
        let mlxBytes = hasLoadedModel ? Memory.cacheMemory : 0
        let trexBytes: Int
        if let trex = LocalRuntimeBackends.trexText, !trexResidentModels.isEmpty {
            trexBytes = Int(clamping: await trex.evictableRamCacheBytes())
        } else {
            trexBytes = 0
        }
        return mlxBytes + trexBytes
    }

    /// The person's Free Up Memory action: unload each candidate that is still
    /// unused, then release cached buffers. Candidates that picked up a lease
    /// or a conversation since they were offered stay loaded.
    func freeUpMemory(unloading candidates: [String]) async -> MemoryReclaimResult {
        let before = ChatResidencyHandoff.sampledAvailableMemoryBytes()
        let stillUnused = Set(await unusedResidentModelNames())
        var unloaded: [String] = []
        for name in candidates where stillUnused.contains(name) {
            if await unload(name: name, reason: .explicit, leaseDrainTimeoutSeconds: 2) {
                unloaded.append(name)
            }
        }
        _ = await reclaimMemoryForSubagentAdmission()
        // host_statistics64 serves third-party callers from a 1 s cache;
        // an earlier second sample can repeat the pre-unload counters.
        try? await Task.sleep(for: .milliseconds(1_100))
        let after = ChatResidencyHandoff.sampledAvailableMemoryBytes()
        genLog.info(
            "freeUpMemory: unloaded=\(unloaded.joined(separator: ","), privacy: .public) before=\(before ?? -1) after=\(after ?? -1)"
        )
        return MemoryReclaimResult(
            unloadedModels: unloaded,
            freedBytes: before.flatMap { b in after.map { $0 - b } })
    }

    /// Releases lock-safe volatile caches immediately (even while a generation is active)
    /// and drains the allocator freed-buffer pool once idle.
    private func trimFreedBufferCache(reason: String, waitForGenerationDrain: Bool = false) async -> Bool {
        // Releasing SSD-backed resident copies, exact-boundary RAM copies, and stale SSM
        // entries is lock-safe during active generation and immediately reclaims gigabytes
        // without touching live KV tensors or hurting SSD prefix hit rates.
        if !modelCache.isEmpty {
            for holder in modelCache.values {
                holder.container.cacheCoordinator?.releaseMemoryPressureCaches()
            }
        }
        guard !Task.isCancelled,
            waitForGenerationDrain || (activeGenerationTasks.isEmpty && Memory.cacheMemory > 0)
        else { return !modelCache.isEmpty }
        // Unlike a committed model teardown, this optional recovery is
        // cancellable while waiting for an embedder/load/other GPU producer.
        let owner = "allocator-trim:\(reason)"
        do {
            try await MetalGate.shared.acquireCancellable(owner, shared: false)
        } catch {
            return false
        }
        // The exclusive GPU gate is the authoritative allocator boundary.
        // A generation wrapper may still be releasing its lease after the
        // producer exits the gate; that bookkeeping must not suppress recovery.
        // Background pressure callbacks still skip newly active generations.
        guard !Task.isCancelled,
            waitForGenerationDrain || activeGenerationTasks.isEmpty
        else {
            await MetalGate.shared.release(owner)
            return false
        }
        let before = Memory.cacheMemory
        Stream.gpu.synchronize()
        if waitForGenerationDrain {
            // The exclusive gate has drained every producer. Optional RAM
            // cache tiers can be rebuilt; model weights and persistent disk
            // entries stay intact. Clearing only the allocator's freed pool
            // cannot recover arrays still retained by paged/SSM caches.
            for holder in modelCache.values {
                holder.container.cacheCoordinator?.releaseVolatile()
            }
        }
        Memory.clearCache()
        Stream.gpu.synchronize()
        let after = Memory.cacheMemory
        await MetalGate.shared.release(owner)
        genLog.info(
            "allocator trim reason=\(reason, privacy: .public) cached_before=\(before) cached_after=\(after)"
        )
        // Another admission or producer may have freed the pool since this
        // caller sampled its refusal. Completing the drain always requests a
        // fresh admission sample, including when this trim freed zero bytes.
        // This grants no arithmetic memory credit or additional engine slots.
        return waitForGenerationDrain || before > after
    }

    /// Unload every resident model with no active generation lease in
    /// response to CRITICAL OS memory pressure. Returns the unloaded names.
    ///
    /// This is one of `.automatic`'s release reasons. Only the user's `.never`
    /// policy skips it: an explicit opt-in to permanent residency is honored
    /// even under pressure (the skip is logged so the behavior is
    /// observable). Models mid-generation are left alone — their buffers
    /// cannot be freed anyway.
    func unloadIdleModelsUnderMemoryPressure() async -> [String] {
        let policy =
            await ServerConfigurationStore.load()?.modelIdleResidencyPolicy
            ?? ServerConfiguration.default.modelIdleResidencyPolicy
        guard policy != .never else {
            genLog.info(
                "memory pressure: idle residency policy is 'never' — keeping resident models"
            )
            // Timeline marker so hang reports show pressure arrived while the
            // user's explicit residency setting kept weights loaded.
            CrashReportingService.recordBreadcrumb(
                category: "model.unload",
                message: "memoryPressure skipped policy=never resident=\(allResidentModelNames.count)"
            )
            return []
        }
        var unloaded: [String] = []
        for name in Array(allResidentModelNames) {
            guard await ModelLease.shared.count(for: name) == 0 else { continue }
            genLog.info(
                "memory pressure: unloading idle model \(name, privacy: .public)"
            )
            CrashReportingService.recordBreadcrumb(
                category: "model.unload",
                message: "memoryPressure model=\(name)"
            )
            if await unload(name: name, reason: .memoryPressure) {
                unloaded.append(name)
            }
        }
        return unloaded
    }

    /// Chat-window-close residency acceleration: shorten the pending idle
    /// unload of chat-sourced resident models to `grace` seconds (default 0
    /// — evict immediately) instead of waiting out the full idle policy.
    ///
    /// Only applies under the `.automatic` and `.afterSeconds` idle policies —
    /// `.immediately` is handled by the caller's existing `unloadModelsNotIn`
    /// path, and `.never` is an explicit user opt-in to permanent residency
    /// that must be respected. Models whose last generation came from the HTTP API, a
    /// plugin, or P2P are left untouched: an unrelated chat window closing
    /// must never shorten residency an API client is relying on.
    ///
    /// Races with API traffic are resolved inside `ModelResidencyManager`:
    /// a new generation's `markActive` cancels the accelerated timer, the
    /// fire path re-checks the lease count, and `isModelStillWanted` is
    /// re-evaluated at fire time so a window reopened before the unload
    /// fires keeps the model warm.
    func accelerateIdleUnloadAfterChatClose(
        keeping activeNames: Set<String>,
        grace: TimeInterval = ModelRuntime.chatCloseUnloadGraceSeconds,
        isModelStillWanted: @Sendable @escaping (String) async -> Bool
    ) async {
        let policy =
            await ServerConfigurationStore.load()?.modelIdleResidencyPolicy
            ?? ServerConfiguration.default.modelIdleResidencyPolicy
        guard Self.releasesForReasons(policy) else { return }

        for name in allResidentModelNames where !activeNames.contains(name) {
            if let source = lastUseSource[name], source != .chatUI { continue }
            guard await ModelLease.shared.count(for: name) == 0 else { continue }
            guard let idleDecisionID = pendingIdleResidencyDecisions[name] else { continue }
            chatCloseReleases.insert(name)
            await ModelResidencyManager.shared.accelerateIdleUnload(
                modelName: name,
                grace: grace,
                ownerDecisionID: idleDecisionID,
                unload: { name in
                    await ModelRuntime.shared.performIdleUnloadIfCurrent(
                        name: name,
                        decisionID: idleDecisionID
                    )
                },
                leaseCount: { name in await ModelLease.shared.count(for: name) },
                isResident: { name in await ModelRuntime.shared.isResident(name: name) },
                shouldStillUnload: { name in
                    let stillWanted = await isModelStillWanted(name)
                    return !stillWanted
                }
            )
        }
    }

    /// Background-task-completion residency release: shorten the pending idle
    /// unload of the model a finished dispatched run (schedule, watcher,
    /// plugin, HTTP agent dispatch, channel) was using, so an open chat
    /// window can warm its own selection again instead of staying cold behind
    /// a resident model whose owning surface already finished.
    ///
    /// This is the dispatched-run mirror of `accelerateIdleUnloadAfterChatClose`
    /// and keeps every protection that path has:
    /// - Only under the `.automatic` or `.afterSeconds` idle policy. `.immediately` already
    ///   unloaded at generation end, and `.never` is an explicit user opt-in
    ///   to permanent residency that a task completion must not override.
    /// - Only the resident this task's source class owns (`lastUseSource`).
    ///   A model that a chat window or another surface generated on since
    ///   keeps its full residency. A detached chat run can release once its
    ///   window has closed and its work has finished.
    /// - `keeping` / `isModelStillWanted` protect models an open window or a
    ///   still-active registry task references, re-checked at fire time, and
    ///   the fire path re-checks the lease count — a follow-up turn or an API
    ///   client generation that starts inside the grace keeps the model warm.
    func accelerateIdleUnloadAfterBackgroundTaskCompleted(
        modelName: String,
        taskSource: RequestSource,
        keeping activeNames: Set<String>,
        grace: TimeInterval = ModelRuntime.chatCloseUnloadGraceSeconds,
        isModelStillWanted: @Sendable @escaping (String) async -> Bool
    ) async {
        let policy =
            await ServerConfigurationStore.load()?.modelIdleResidencyPolicy
            ?? ServerConfiguration.default.modelIdleResidencyPolicy
        guard Self.releasesForReasons(policy) else { return }

        guard let name = residentKey(matching: modelName) else { return }
        guard !activeNames.contains(name) else { return }
        guard lastUseSource[name] == taskSource else { return }
        guard await ModelLease.shared.count(for: name) == 0 else { return }
        guard let idleDecisionID = pendingIdleResidencyDecisions[name] else { return }
        await ModelResidencyManager.shared.accelerateIdleUnload(
            modelName: name,
            grace: grace,
            ownerDecisionID: idleDecisionID,
            unload: { name in
                await ModelRuntime.shared.performIdleUnloadIfCurrent(
                    name: name,
                    decisionID: idleDecisionID
                )
            },
            leaseCount: { name in await ModelLease.shared.count(for: name) },
            isResident: { name in await ModelRuntime.shared.isResident(name: name) },
            shouldStillUnload: { name in
                let stillWanted = await isModelStillWanted(name)
                return !stillWanted
            }
        )
    }

    func cachedModelSummaries(refreshTopology: Bool = false) async -> [ModelCacheSummary] {
        if refreshTopology {
            for holder in modelCache.values {
                holder.cacheTopology = await holder.container.cacheTopologySnapshot()
            }
        }
        var summaries = modelCache.values.map { holder in
            let activeConfig = holder.container.cacheCoordinator?.config
            return ModelCacheSummary(
                name: holder.name,
                bytes: holder.weightsSizeBytes,
                isCurrent: holder.name == currentModelName,
                draftStrategyDescription: Self.describeDraftStrategy(
                    (try? holder.nativeMTPAdmission.requestStrategy(
                        loaded: holder.draftStrategy,
                        mtp: ServerRuntimeSettingsStore.snapshot().mtp
                    ))
                ),
                nativeMTPDepth: Self.nativeMTPDepth(
                    (try? holder.nativeMTPAdmission.requestStrategy(
                        loaded: holder.draftStrategy,
                        mtp: ServerRuntimeSettingsStore.snapshot().mtp
                    ))
                ),
                dflash2BlockSize: holder.dflash2BlockSize,
                nativeMTPStatus: holder.nativeMTPStatus,
                nativeMTPReason: holder.nativeMTPReason,
                cacheStats: holder.container.cacheCoordinator?.snapshotStats(),
                cacheTopology: holder.cacheTopology,
                activeCachePolicy: activeConfig.map {
                    ActiveCachePolicy(
                        maxKVSize: $0.defaultMaxKVSize,
                        longPromptMultiplier: $0.longPromptMultiplier,
                        pagedRAMEnabled: $0.usePagedCache || $0.residentEntryBytes > 0,
                        diskL2Enabled: $0.enableDiskCache,
                        diskL2MaxGB: Double($0.diskCacheMaxGB)
                    )
                },
                generationDefaults: holder.generationDefaults,
                cacheDiskDirectory: activeConfig?.diskCacheDir,
                residentRAMStats: holder.container.cacheCoordinator.flatMap { coordinator in
                    guard coordinator.usesExactBoundaryResidentRAMTier else { return nil }
                    let stats = coordinator.exactBoundaryResidentStats
                    return ResidentRAMStats(
                        entries: stats.entries,
                        bytes: stats.bytes,
                        hits: stats.hits,
                        budgetBytes: coordinator.config.residentEntryBytes
                    )
                },
                engineLabel: "vMLX"
            )
        }
        #if canImport(TrexLM)
            if LocalRuntimeBackends.trexText != nil {
                let trexSummaries = await TrexTextBackend.shared.runtimeCacheSummaries()
                summaries.append(contentsOf: trexSummaries)
            }
        #endif
        return summaries.sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            return lhs.name < rhs.name
        }
    }

    /// Result of a user-initiated SSD cache purge.
    struct DiskCacheClearResult: Sendable {
        /// Bytes that were counted against the quota before clearing.
        let reclaimedBytes: Int
        /// How many resident models had their coordinator cleared.
        let clearedModelCount: Int
        /// True when nothing was resident, so only the on-disk sweep ran.
        let clearedWithoutResidentModel: Bool
        let error: String?
    }

    /// Metadata only; no holder, coordinator, weights or KV arrays survive unload.
    private struct RetiredDiskQuota: Sendable {
        let directory: URL
        let modelKey: String?
        let settings: VMLXServerCacheSettings
        let capBytes: Int
    }
    private var retiredDiskQuotas: [String: RetiredDiskQuota] = [:]

    private func rememberDiskQuotaBeforeUnload(name: String) {
        guard let holder = modelCache[name], let settings = holder.cacheSettings,
            let coordinator = holder.container.cacheCoordinator,
            coordinator.config.enableDiskCache,
            let directory = coordinator.config.diskCacheDir,
            let disk = coordinator.diskCache
        else { return }
        retiredDiskQuotas[name] = RetiredDiskQuota(
            directory: directory, modelKey: coordinator.config.modelKey,
            settings: settings, capBytes: disk.maxSizeBytes)
    }

    private var diskCapRefreshTask: Task<VMLXServerCacheSettings, Never>?

    /// Serialize saves without occupying the runtime actor while a store holds
    /// the quota lock. Read the latest settings after earlier updates finish,
    /// so delayed notifications cannot replay an older saved size.
    func refreshDiskCacheCaps() async {
        let targets = modelCache.values.compactMap { holder -> (CacheCoordinator, VMLXServerCacheSettings, Bool?)? in
            guard let previous = holder.cacheSettings,
                let coordinator = holder.container.cacheCoordinator
            else { return nil }
            return (coordinator, previous, holder.keepCacheInRAMOverride)
        }
        let predecessor = diskCapRefreshTask
        let task = Task.detached(priority: .utility) {
            _ = await predecessor?.value
            let cache = ServerRuntimeSettingsStore.snapshot().cache
            var caps: [URL: Int] = [:]
            for (coordinator, previous, ramOverride) in targets {
                let effective = Self.effectiveCache(cache, keepCacheInRAM: ramOverride)
                guard !previous.requiresModelReload(comparedTo: effective),
                    coordinator.config.enableDiskCache,
                    let directory = coordinator.config.diskCacheDir
                else { continue }
                let root = directory.standardizedFileURL.resolvingSymlinksInPath()
                let cap = caps[root] ?? Int(clamping: Self.diskCacheCap(
                    for: effective, directory: root,
                    previousCapBytes: coordinator.snapshotStats().diskStats.map { Int64($0.maxSizeBytes) }
                ).capBytes)
                caps[root] = cap
                coordinator.updateDiskCap(bytes: cap)
            }
            return cache
        }
        diskCapRefreshTask = task
        let applied = await task.value
        if let trex = LocalRuntimeBackends.trexText {
            let root = Self.diskCacheDirectoryForDisplay(for: applied)
            if let pct = applied.blockDisk.maxSizePercent, pct.isFinite, pct > 0 {
                await trex.updateDiskQuota(
                    ssdMiB: nil,
                    ssdMaxPct: Float(min(pct, 95.0)),
                    directory: root
                )
            } else if let gb = applied.blockDisk.maxSizeGB, gb.isFinite, gb > 0 {
                await trex.updateDiskQuota(
                    ssdMiB: max(1, UInt64((gb * 1024.0).rounded())),
                    ssdMaxPct: nil,
                    directory: root
                )
            } else {
                let resolvedCap = Self.diskCacheCap(for: applied, directory: root)
                if resolvedCap.capBytes > 0 {
                    await trex.updateDiskQuota(
                        ssdMiB: max(1, UInt64(resolvedCap.capBytes) / 1_048_576),
                        ssdMaxPct: nil,
                        directory: root
                    )
                }
            }
        }
        guard ServerRuntimeSettingsStore.snapshot().cache == applied else { return }
        for holder in modelCache.values {
            let effective = Self.effectiveCache(applied, keepCacheInRAM: holder.keepCacheInRAMOverride)
            guard let previous = holder.cacheSettings,
                !previous.requiresModelReload(comparedTo: effective),
                let coordinator = holder.container.cacheCoordinator,
                targets.contains(where: { $0.0 === coordinator })
            else { continue }
            holder.cacheSettings = effective
        }
    }

    /// The automatic disk cap is a share of free space, so it goes stale as
    /// other apps fill the volume; settings saves alone never re-resolve it.
    /// Generations re-resolve it at most this often. Explicit percent/GB caps
    /// do not depend on free space and are left alone.
    static let automaticDiskCapRefreshInterval: TimeInterval = 60
    private var lastAutomaticDiskCapRefresh: Date?

    func refreshAutomaticDiskCacheCapsIfDue(now: Date = Date()) async {
        guard Self.diskCapFollowsFreeSpace(ServerRuntimeSettingsStore.snapshot().cache),
            Self.automaticDiskCapRefreshIsDue(last: lastAutomaticDiskCapRefresh, now: now)
        else { return }
        lastAutomaticDiskCapRefresh = now
        await refreshDiskCacheCaps()
    }

    nonisolated static func automaticDiskCapRefreshIsDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= automaticDiskCapRefreshInterval
    }

    /// True when `diskCacheCap` resolves through the automatic free-space rule.
    nonisolated static func diskCapFollowsFreeSpace(_ cache: VMLXServerCacheSettings) -> Bool {
        DiskCacheCapPolicy.resolve(
            percent: cache.blockDisk.maxSizePercent, legacyGB: diskCapGB(cache),
            totalBytes: 1, freeBytes: 0, ownBytes: 0
        ).rule == .automatic
    }

    private nonisolated static func diskCapGB(_ cache: VMLXServerCacheSettings) -> Double? {
        cache.pagedKV.enabled || cache.blockDisk.enabled ? cache.blockDisk.maxSizeGB : cache.legacyDisk.maxSizeGB
    }

    nonisolated static func diskCacheCap(
        for cache: VMLXServerCacheSettings, directory: URL, previousCapBytes: Int64? = nil
    ) -> DiskCacheCapPolicy.Resolution {
        let volume = DiskCacheVolumeSnapshot.read(directory: directory)
        let trexBytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: directory)
        let combinedOwnBytes: Int64?
        if let own = volume.ownBytes {
            let (sum, overflow) = own.addingReportingOverflow(trexBytes)
            combinedOwnBytes = overflow ? .max : sum
        } else {
            combinedOwnBytes = trexBytes > 0 ? trexBytes : nil
        }
        return DiskCacheCapPolicy.resolve(
            percent: cache.blockDisk.maxSizePercent,
            legacyGB: diskCapGB(cache),
            totalBytes: volume.totalBytes,
            freeBytes: volume.freeBytes,
            ownBytes: combinedOwnBytes,
            previousCapBytes: previousCapBytes
        )
    }

    /// Sample outside the runtime actor: SQLite and cache locks can wait behind
    /// a store. Retired models retain only their root/fingerprint/settings;
    /// pressure history itself survives idle unload in the engine.
    func diskCacheQuotaSnapshots(
        matching settings: VMLXServerCacheSettings? = nil, modelName: String? = nil,
        session: String? = nil
    ) async -> [DiskCacheQuotaSnapshot] {
        let canonical = modelName.flatMap { ModelManager.findInstalledModelFromCache(named: $0)?.name }
        func matches(_ name: String) -> Bool {
            modelName == nil || name == modelName || name == canonical
        }
        let resident = modelCache.compactMap { name, holder -> CacheCoordinator? in
            guard matches(name) else { return nil }
            if let settings {
                let effective = Self.effectiveCache(settings, keepCacheInRAM: holder.keepCacheInRAMOverride)
                guard holder.cacheSettings == effective else { return nil }
            }
            return holder.container.cacheCoordinator
        }
        let retired = retiredDiskQuotas.compactMap { name, entry -> RetiredDiskQuota? in
            guard matches(name), modelCache[name] == nil else { return nil }
            if let settings, entry.settings.requiresModelReload(comparedTo: settings) { return nil }
            return entry
        }
        let matchingTrexModels = trexResidentModels.filter(matches).sorted()
        let trexUsage: LocalPrefixCacheUsage? =
            (!matchingTrexModels.isEmpty ? await LocalRuntimeBackends.trexText?.cacheUsage(modelName: modelName) : nil)
        let fallbackCacheSettings = settings ?? ServerRuntimeSettingsStore.snapshot().cache

        return await Task.detached(priority: .utility) {
            let live = resident.compactMap { coordinator -> DiskCacheQuotaSnapshot? in
                guard coordinator.config.enableDiskCache,
                    let stats = coordinator.snapshotStats().diskStats,
                    let directory = coordinator.config.diskCacheDir
                else { return nil }
                let trexBytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: directory)
                let (combinedUsed, overflow) = Int64(stats.currentPayloadBytes)
                    .addingReportingOverflow(trexBytes)
                let usedBytes = Int(clamping: overflow ? Int64.max : combinedUsed)
                let pressure = session.flatMap { stats.capacityPressureByChain[$0] }
                let event = session == nil ? stats.lastPressureEvent : pressure?.event
                return DiskCacheQuotaSnapshot(
                    directory: directory,
                    usage: DiskCacheUsage(
                        usedBytes: usedBytes, maxBytes: stats.maxSizeBytes,
                        evictions: stats.evictions, pressureKind: event?.kind.rawValue,
                        pressureChainId: event?.chainId,
                        pressureSeq: Int(clamping: pressure?.sequence ?? stats.pressureEventSeq)))
            }
            let idle = retired.compactMap { entry -> DiskCacheQuotaSnapshot? in
                let cap = Self.diskCacheCap(
                    for: settings ?? entry.settings, directory: entry.directory,
                    previousCapBytes: Int64(entry.capBytes))
                let records = DiskCachePressureHistory.records(
                    directory: entry.directory, modelKey: entry.modelKey,
                    maxSizeBytes: Int(clamping: cap.capBytes))
                let pressure = session.flatMap { records[$0] }
                    ?? (session == nil ? records.values.max(by: { $0.tick < $1.tick }) : nil)
                let volume = DiskCacheVolumeSnapshot.read(directory: entry.directory)
                let trexBytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: entry.directory)
                let (combinedUsed, overflow) = (volume.ownBytes ?? 0).addingReportingOverflow(trexBytes)
                return DiskCacheQuotaSnapshot(
                    directory: entry.directory,
                    usage: DiskCacheUsage(
                        usedBytes: Int(clamping: overflow ? Int64.max : combinedUsed),
                        maxBytes: Int(clamping: cap.capBytes), evictions: 0,
                        pressureKind: pressure?.event.kind.rawValue,
                        pressureChainId: pressure?.event.chainId,
                        pressureSeq: Int(clamping: pressure?.sequence ?? 0)))
            }
            var snapshots = live + idle
            if let trexUsage {
                let rawDir = trexUsage.diskDirectory
                    ?? Self.diskCacheDirectoryForDisplay(for: fallbackCacheSettings)
                let rootDir =
                    rawDir.lastPathComponent == "trex_prefix"
                    ? rawDir.deletingLastPathComponent().standardizedFileURL
                    : rawDir.standardizedFileURL
                let onDiskTrexBytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: rootDir)
                let trexBytes = max(Int(clamping: trexUsage.diskBytes), Int(clamping: onDiskTrexBytes))
                let maxBytes: Int = {
                    if let budget = trexUsage.diskBudgetBytes, budget > 0 {
                        return Int(clamping: budget)
                    }
                    let cap = Self.diskCacheCap(for: fallbackCacheSettings, directory: rootDir)
                    return Int(clamping: cap.capBytes)
                }()
                if !snapshots.contains(where: { $0.directory.standardizedFileURL == rootDir }) {
                    snapshots.append(
                        DiskCacheQuotaSnapshot(
                            directory: rootDir,
                            usage: DiskCacheUsage(
                                usedBytes: trexBytes,
                                maxBytes: maxBytes,
                                evictions: 0
                            )
                        )
                    )
                }
            }
            return snapshots
        }.value
    }

    /// Serializes with runtime cache IO and removes indexed payloads and linked
    /// companions. Preserves unknown files, weights and volatile caches.
    @discardableResult
    func clearDiskCaches(directory: URL? = nil) async -> DiskCacheClearResult {
        let configuredDirectory =
            ServerRuntimeSettingsStore.load()
            .map { Self.diskCacheDirectoryForDisplay(for: $0.cache) }
            ?? OsaurusPaths.diskKVCache()
        // Reuse may be disabled while saved files remain. Resolve the same
        // configured root Settings displays, not the runtime admission gate.
        // A notice clears the root it measured. The Settings action clears
        // both active roots and the saved root, including after a path change.
        let observedDirectories = await diskCacheQuotaSnapshots().map(\.directory)
        let directories = directory.map { [$0] } ?? (observedDirectories + [configuredDirectory])
        let roots = Set(directories.map(\.standardizedFileURL))
        let hadResidentModel = !modelCache.isEmpty || !trexResidentModels.isEmpty
        // Measure `trex_prefix` bytes BEFORE asking TREX to clear its disk tier,
        // then clear TREX's disk tier BEFORE `SafeDiskCachePurge.stageClear` so
        // TREX flushes/stops writing and reclaimed bytes are accounted accurately.
        let preClearTrexBytes: Int64 = roots.reduce(Int64(0)) { total, root in
            let bytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: root)
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? .max : sum
        }
        if let trex = LocalRuntimeBackends.trexText {
            try? await trex.clearPrefixCache(modelName: nil, scope: .diskOnly)
        }
        let midClearTrexBytes: Int64 = roots.reduce(Int64(0)) { total, root in
            let bytes = SafeDiskCachePurge.trexPrefixCacheBytes(in: root)
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? .max : sum
        }
        let trexReclaimedByBackend = Int(clamping: max(0, preClearTrexBytes - midClearTrexBytes))
        // A resident coordinator keeps its own account of what is on disk. The
        // purge changes the directory behind its back, so each one writing to a
        // purged root is asked to re-read it afterwards.
        let residentDiskCoordinators: [(rootPath: String, coordinator: CacheCoordinator)] =
            modelCache.values.compactMap { holder in
                guard let coordinator = holder.container.cacheCoordinator,
                    coordinator.config.enableDiskCache,
                    let directory = coordinator.config.diskCacheDir
                else { return nil }
                return (rootPath: directory.standardizedFileURL.path, coordinator: coordinator)
            }
        let result = await Task.detached(priority: .utility) { () -> SafeDiskCachePurge.Result in
            let (combined, changedRootPaths, stagedForUnlink): (SafeDiskCachePurge.Result, Set<String>, [URL]) =
                MLXCacheIOLock.withSerializedMLXCacheIO {
                    var combined = SafeDiskCachePurge.Result()
                    var errors: [String] = []
                    var changedRootPaths = Set<String>()
                    var stagedForUnlink: [URL] = []
                    for root in roots.sorted(by: { $0.path < $1.path }) {
                        let (result, staged) = SafeDiskCachePurge.stageClear(directory: root)
                        stagedForUnlink.append(contentsOf: staged)
                        combined.reclaimedBytes += result.reclaimedBytes
                        combined.removedFiles += result.removedFiles
                        if let error = result.error { errors.append(error) }
                        // A refused purge touched nothing; a failed one may
                        // still have removed payloads before it stopped.
                        if result.error == nil || result.removedFiles > 0 {
                            // Queued writes are absent from the index the purge just scanned.
                            // Cancel their publication before releasing the writer's IO lock,
                            // including writers retained after model unload.
                            DiskCache.invalidatePendingWrites(in: root)
                            changedRootPaths.insert(root.path)
                            if result.error == nil { DiskCachePressureHistory.clear(directory: root) }
                        }
                    }
                    combined.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
                    return (combined, changedRootPaths, stagedForUnlink)
                }
            // Unlink renamed `.evict.rm` files off-lock so active chats never wait on
            // APFS extent reclamation while holding `MLXCacheIOLock`.
            SafeDiskCachePurge.unlinkStaged(stagedForUnlink)
            // Deliberately after the serialized closure has returned. The
            // runtime's store path takes its quota lock first and the cache-IO
            // lock second; reconciling takes the quota lock, so doing it while
            // still holding the cache-IO lock would invert that order and can
            // deadlock against an in-flight store. It waits behind such a store
            // and walks the directory, which is why it runs on this task and
            // not on the actor.
            for entry in residentDiskCoordinators where changedRootPaths.contains(entry.rootPath) {
                // False means the index was busy or the directory could not be
                // read; the runtime retries on its own after its next store.
                if !entry.coordinator.reconcileDiskAccounting() {
                    genLog.notice("disk cache accounting not reconciled after clear; the runtime will retry")
                }
            }
            return combined
        }.value
        return DiskCacheClearResult(
            reclaimedBytes: result.reclaimedBytes + trexReclaimedByBackend,
            clearedModelCount: 0,
            clearedWithoutResidentModel: !hadResidentModel,
            error: result.error
        )
    }

    /// Final monotonic cache counters for one resident holder. The caller
    /// captures this only after its BatchEngine is shut down, then publishes
    /// it to the registry only after removing the holder from `modelCache`.
    /// That live-to-retired ordering keeps every counter represented exactly
    /// once during model handoff.
    private static func processLifetimeCacheCounters(
        for holder: SessionHolder
    ) -> ProcessLifetimeBatchCounters? {
        guard let stats = holder.container.cacheCoordinator?.snapshotStats() else {
            return nil
        }
        return ProcessLifetimeBatchCounters(
            prefixHits: stats.pagedStats?.cacheHits ?? 0,
            prefixMisses: stats.pagedStats?.cacheMisses ?? 0,
            pagedEvictions: stats.pagedStats?.evictions ?? 0,
            diskL2Hits: stats.diskStats?.hits ?? 0,
            diskL2Misses: stats.diskStats?.misses ?? 0,
            diskL2Stores: stats.diskStats?.stores ?? 0,
            ssmCompanionHits: stats.ssmStats.hits,
            ssmCompanionMisses: stats.ssmStats.misses,
            ssmCompanionReDerives: stats.ssmStats.reDerives,
            diskL2Evictions: stats.diskStats?.evictions ?? 0,
            diskL2EvictedBytes: Int(clamping: stats.diskStats?.evictedBytes ?? 0),
            diskL2QuotaPasses: stats.diskStats?.quotaPasses ?? 0,
            diskL2FailedIndexWrites: stats.diskStats?.failedIndexWrites ?? 0,
            diskL2PressureEventSeq: Int(clamping: stats.diskStats?.pressureEventSeq ?? 0)
        )
    }

    /// Resolve the canonical installed identity before asking the vMLX
    /// registry for one model's actor-consistent capacity. A preloaded model
    /// can legitimately return nil until its first generation creates the
    /// shared BatchEngine.
    func batchEngineCapacitySnapshot(
        for requestedModelName: String,
        reconcilingTo configuredMaximum: Int? = nil
    ) async -> ModelBatchCapacitySnapshot? {
        let canonical =
            ModelManager.findInstalledModel(named: requestedModelName)?.name
            ?? requestedModelName
        if let vmlx = await MLXBatchAdapter.capacitySnapshot(
            for: canonical,
            reconcilingTo: configuredMaximum
        ) {
            return vmlx
        }
        if let trex = LocalRuntimeBackends.trexText {
            if let configuredMaximum,
                await trex.batchCapacitySnapshot(modelName: canonical) != nil
            {
                await trex.updateMaxBatchSize(configuredMaximum, modelName: canonical)
            }
            if let snap = await trex.batchCapacitySnapshot(modelName: canonical) {
                return ModelBatchCapacitySnapshot(
                    modelName: snap.modelName,
                    requestedMaximum: snap.requestedMaximum,
                    architectureMaximum: snap.architectureMaximum,
                    configuredMaximum: snap.configuredMaximum,
                    activeCount: snap.activeCount,
                    pendingCount: snap.pendingCount,
                    nominalAvailableCount: snap.nominalAvailableCount,
                    activeHighWatermark: snap.activeHighWatermark,
                    isAcceptingRequests: snap.isAcceptingRequests,
                    isShutdown: snap.isShutdown
                )
            }
        }
        return nil
    }

    /// The resident set a chat-owned handoff may reclaim. A nil source is a
    /// legacy/preload resident and remains chat-owned for backwards
    /// compatibility; explicit API/plugin/P2P/scheduled owners are protected.
    func chatOwnedCachedModelSummaries(
        refreshTopology: Bool = false
    ) async -> [ModelCacheSummary] {
        let summaries = await cachedModelSummaries(refreshTopology: refreshTopology)
        return summaries.filter { Self.isChatOwnedResidencySource(lastUseSource[$0.name]) }
    }

    nonisolated static func isChatOwnedResidencySource(_ source: RequestSource?) -> Bool {
        source == nil || source == .chatUI || source == .evaluation
    }

    /// Nested subagents may reuse a model resident for another surface. They
    /// must not steal its ownership marker merely by generating on it.
    nonisolated static func resolvedResidencySource(
        existing: RequestSource?,
        incoming: RequestSource,
        preserveExisting: Bool
    ) -> RequestSource {
        if preserveExisting, let existing { return existing }
        return incoming
    }

    func preencodeLiveVoiceAudioIfResident(
        modelName: String,
        attachmentId: UUID,
        samples: [Float],
        sampleRate: Int
    ) async -> LiveVoiceAudioPreencodeResult {
        guard !samples.isEmpty, sampleRate > 0 else {
            return LiveVoiceAudioPreencodeResult(
                status: .skippedNoSamples,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: nil
            )
        }

        guard ModelFamilyNames.isNemotronOmniFamily(modelName) else {
            return LiveVoiceAudioPreencodeResult(
                status: .skippedUnsupportedModel,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: nil
            )
        }

        let deletionAccess: ModelDeletionAccessLease
        do {
            deletionAccess = try await beginModelDeletionProtectedAccess(
                modelID: "",
                modelName: modelName
            )
        } catch {
            return LiveVoiceAudioPreencodeResult(
                status: .failed,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: "Cancelled while waiting for model deletion to finish"
            )
        }
        defer { finishModelDeletionProtectedAccess(deletionAccess) }

        guard
            let holder = modelCache[modelName]
                ?? modelCache.values.first(where: {
                    $0.name.caseInsensitiveCompare(modelName) == .orderedSame
                })
        else {
            return LiveVoiceAudioPreencodeResult(
                status: .skippedModelNotResident,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: nil
            )
        }

        guard await markModelActiveForResidency(holder.name) else {
            return LiveVoiceAudioPreencodeResult(
                status: .skippedModelNotResident,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: nil
            )
        }
        // Live voice runs inside the chat UI, so its residency is chat-scoped.
        lastUseSource[holder.name] = .chatUI
        await ModelLease.shared.acquire(holder.name)
        guard
            let soloLease = await MLXBatchAdapter.Registry.shared.acquireSoloLease(
                for: holder.name
            )
        else {
            await ModelLease.shared.release(holder.name)
            await scheduleIdleResidency(for: holder.name)
            return LiveVoiceAudioPreencodeResult(
                status: .failed,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: "Cancelled before audio encoding started"
            )
        }

        final class OutBox: @unchecked Sendable {
            var result: LiveVoiceAudioPreencodeResult?
        }
        let box = OutBox()

        // Serialize the audio-encoder `MLX.eval` against every other GPU
        // producer (generation, embedding, model load) through the shared
        // Metal gate, owner `gen:<model>` — the same gate
        // `MLXBatchAdapter.prepareInput` takes for its in-generation
        // preencode. Without it, a live-voice attach landing while a chat
        // generation is in flight runs two unsynchronized command buffers and
        // trips `AGXG17XFamilyCommandBuffer` asserts (issue #1632). Balanced
        // on every exit path below.
        //
        // Cancellation-aware: a cancelled attach gives up the wait instead of
        // parking behind a wedged producer. No gate is held on the throw path.
        do {
            try await MetalGate.shared.enterGeneration(model: holder.name)
        } catch {
            await soloLease.release()
            await ModelLease.shared.release(holder.name)
            await scheduleIdleResidency(for: holder.name)
            return LiveVoiceAudioPreencodeResult(
                status: .failed,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: "Cancelled while waiting for the GPU gate"
            )
        }

        do {
            try await holder.container.perform { context in
                guard let omni = context.model as? NemotronHOmni else {
                    box.result = LiveVoiceAudioPreencodeResult(
                        status: .skippedModelUnavailable,
                        sampleCount: samples.count,
                        sampleRate: sampleRate,
                        encodeMs: 0,
                        message: "Resident model is not NemotronHOmni"
                    )
                    return
                }

                let startedAt = CFAbsoluteTimeGetCurrent()
                guard
                    case .preEncoded(let encodedSamples, let encodedSampleRate, let embedding) =
                        try MLXBatchAdapter.preencodedAudio(
                            .samples(samples, sampleRate: sampleRate),
                            using: omni
                        )
                else {
                    box.result = LiveVoiceAudioPreencodeResult(
                        status: .skippedModelUnavailable,
                        sampleCount: samples.count,
                        sampleRate: sampleRate,
                        encodeMs: 0,
                        message: "Nemotron audio encoder returned no embedding"
                    )
                    return
                }

                let encodeMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
                LiveVoiceAudioInputRegistry.shared.storePreencoded(
                    samples: encodedSamples,
                    sampleRate: encodedSampleRate,
                    sourceSampleCount: samples.count,
                    sourceSampleRate: sampleRate,
                    embedding: embedding,
                    encodeMs: encodeMs,
                    for: attachmentId
                )
                box.result = LiveVoiceAudioPreencodeResult(
                    status: .stored,
                    sampleCount: samples.count,
                    sampleRate: sampleRate,
                    encodeMs: encodeMs,
                    message: nil
                )
            }
        } catch {
            await MetalGate.shared.exitGeneration(model: holder.name)
            await soloLease.release()
            await ModelLease.shared.release(holder.name)
            await scheduleIdleResidency(for: holder.name)
            return LiveVoiceAudioPreencodeResult(
                status: .failed,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: String(describing: error)
            )
        }

        await MetalGate.shared.exitGeneration(model: holder.name)
        await soloLease.release()
        await ModelLease.shared.release(holder.name)
        await scheduleIdleResidency(for: holder.name)

        return box.result
            ?? LiveVoiceAudioPreencodeResult(
                status: .skippedModelUnavailable,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                encodeMs: 0,
                message: nil
            )
    }

    // MARK: - Model lifecycle

    /// Defensive helper: cancels and awaits every tracked generation task
    /// (optionally filtered to one model). Explicit unload must call this
    /// before `waitForZero(name)`: the wrapper releases its `ModelLease` only
    /// after its producer drains, so waiting first can deadlock the very task
    /// that owns the lease. Idle-policy unload is intentionally different — it
    /// waits for valid foreground work to finish without cancelling it. At quit
    /// this also guarantees *all* concurrent streams are cancelled, not just
    /// the most recent. Callers should still treat the lease as authoritative.
    private func cancelActiveGeneration(for modelName: String? = nil) async {
        let records = activeGenerationTasks.filter { _, record in
            modelName == nil || record.modelName == modelName
        }
        guard !records.isEmpty else { return }
        for (_, record) in records { record.task.cancel() }
        for (_, record) in records { _ = await record.task.value }
        for id in records.keys { activeGenerationTasks.removeValue(forKey: id) }
    }

    /// Allocate a monotonic id for a new generation wrapper task.
    private func allocateGenerationTaskID() -> UInt64 {
        nextGenerationTaskID &+= 1
        return nextGenerationTaskID
    }

    /// Remove a generation record once its wrapper task finishes on its own
    /// (success or cancellation), so the tracking dictionary doesn't grow
    /// unbounded across a long-lived process.
    private func clearGenerationTask(id: UInt64) {
        activeGenerationTasks.removeValue(forKey: id)
    }

    /// Quit-path helper: cancel every in-flight generation across all models
    /// without evicting containers or freeing buffers. Run early in the
    /// termination sequence so SSE producers stop and the HTTP server's
    /// graceful shutdown can drain its child channels; `clearAll(quit:)`
    /// performs the full container/GPU teardown afterward.
    func cancelAllGenerations() async {
        await MLXBatchAdapter.Registry.shared.shutdownAll()
        await cancelActiveGeneration()
        if let trex = LocalRuntimeBackends.trexText {
            await trex.cancel(modelName: nil)
        }
    }

    /// Bounded GPU/Metal teardown for out-of-process CLIs (e.g.
    /// `osaurus-evals`) that load MLX and then exit. Mirrors the host
    /// app's quit teardown (`AppDelegate.applicationShouldTerminate`
    /// phase 3): cancel in-flight generations, then `clearAll(quit: true)`
    /// so a stuck lease can't wedge exit or crash the Metal teardown. The
    /// caller should follow with `Darwin._exit` to skip the MLX/Metal C++
    /// static destructors that would otherwise hang at process exit. The
    /// caller is responsible for bounding this with a deadline.
    public static func shutdownForOutOfProcessExit() async {
        await shared.cancelAllGenerations()
        await shared.clearAll(quit: true)
    }

    /// Public passthrough to the aggregated `BatchEngine` diagnostics
    /// (KV prefix hits/misses, disk-L2, SSM companion, paged state). The
    /// underlying `MLXBatchAdapter`/`Registry` types are internal, so the
    /// eval harness — which runs in-process and wants a before/after KV
    /// cache snapshot per case to prove prefix reuse — reads them through
    /// this accessor rather than reaching into the MLX layer. `nil` when
    /// no engine is resolved yet (e.g. a remote-only run).
    public static func batchDiagnosticsSnapshot() async -> BatchDiagnosticsSnapshot? {
        let vmlx = await MLXBatchAdapter.snapshotDiagnostics()
        let trex = await LocalRuntimeBackends.trexText?.diagnosticsSnapshot()
        return mergeBatchDiagnosticsSnapshots(vmlx, trex)
    }

    nonisolated static func mergeBatchDiagnosticsSnapshots(
        _ vmlx: BatchDiagnosticsSnapshot?,
        _ trex: BatchDiagnosticsSnapshot?
    ) -> BatchDiagnosticsSnapshot? {
        switch (vmlx, trex) {
        case (nil, nil):
            return nil
        case (let v?, nil):
            return v
        case (nil, let t?):
            return t
        case (let v?, let t?):
            func saturatingAdd(_ a: Int, _ b: Int) -> Int {
                let (sum, overflow) = a.addingReportingOverflow(b)
                return overflow ? Int.max : sum
            }
            let summaries = [v.engineCapacitySummary, t.engineCapacitySummary]
                .compactMap { s -> String? in
                    guard let s, !s.isEmpty else { return nil }
                    return s
                }
            let depths = [v.nativeMTPDepthSummary, t.nativeMTPDepthSummary]
                .compactMap { s -> String? in
                    guard let s, !s.isEmpty else { return nil }
                    return s
                }
            return BatchDiagnosticsSnapshot(
                pendingCount: saturatingAdd(v.pendingCount, t.pendingCount),
                activeCount: saturatingAdd(v.activeCount, t.activeCount),
                activeHighWatermark: max(v.activeHighWatermark, t.activeHighWatermark),
                configuredEngineCapacity: saturatingAdd(v.configuredEngineCapacity, t.configuredEngineCapacity),
                nominalAvailableCapacity: saturatingAdd(v.nominalAvailableCapacity, t.nominalAvailableCapacity),
                engineCapacitySummary: summaries.isEmpty ? nil : summaries.joined(separator: ", "),
                decodeSplitCount: saturatingAdd(v.decodeSplitCount, t.decodeSplitCount),
                turboQuantCompressions: saturatingAdd(v.turboQuantCompressions, t.turboQuantCompressions),
                isAcceptingRequests: v.isAcceptingRequests && t.isAcceptingRequests,
                loadedModelCount: max(v.loadedModelCount, t.loadedModelCount),
                nativeMTPModelCount: saturatingAdd(v.nativeMTPModelCount, t.nativeMTPModelCount),
                nativeMTPDepthSummary: depths.isEmpty ? nil : depths.joined(separator: ", "),
                cacheEnabledModelCount: saturatingAdd(v.cacheEnabledModelCount, t.cacheEnabledModelCount),
                hybridModelCount: saturatingAdd(v.hybridModelCount, t.hybridModelCount),
                pagedIncompatibleModelCount: saturatingAdd(
                    v.pagedIncompatibleModelCount,
                    t.pagedIncompatibleModelCount
                ),
                prefixHits: saturatingAdd(v.prefixHits, t.prefixHits),
                prefixMisses: saturatingAdd(v.prefixMisses, t.prefixMisses),
                pagedEvictions: saturatingAdd(v.pagedEvictions, t.pagedEvictions),
                diskL2Hits: saturatingAdd(v.diskL2Hits, t.diskL2Hits),
                diskL2Misses: saturatingAdd(v.diskL2Misses, t.diskL2Misses),
                diskL2Stores: saturatingAdd(v.diskL2Stores, t.diskL2Stores),
                ssmCompanionHits: saturatingAdd(v.ssmCompanionHits, t.ssmCompanionHits),
                ssmCompanionMisses: saturatingAdd(v.ssmCompanionMisses, t.ssmCompanionMisses),
                ssmCompanionReDerives: saturatingAdd(v.ssmCompanionReDerives, t.ssmCompanionReDerives),
                diskL2PayloadBytes: saturatingAdd(v.diskL2PayloadBytes, t.diskL2PayloadBytes),
                diskL2MaxBytes: max(v.diskL2MaxBytes, t.diskL2MaxBytes),
                diskL2Evictions: saturatingAdd(v.diskL2Evictions, t.diskL2Evictions),
                diskL2EvictedBytes: saturatingAdd(v.diskL2EvictedBytes, t.diskL2EvictedBytes),
                diskL2QuotaPasses: saturatingAdd(v.diskL2QuotaPasses, t.diskL2QuotaPasses),
                diskL2LastQuotaPassMs: max(v.diskL2LastQuotaPassMs, t.diskL2LastQuotaPassMs),
                diskL2FailedIndexWrites: saturatingAdd(v.diskL2FailedIndexWrites, t.diskL2FailedIndexWrites),
                diskL2PressureEventSeq: saturatingAdd(v.diskL2PressureEventSeq, t.diskL2PressureEventSeq),
                diskL2PressureKind: v.diskL2PressureKind ?? t.diskL2PressureKind,
                diskL2PressureChainId: v.diskL2PressureChainId ?? t.diskL2PressureChainId,
                lastCacheRestore: t.lastCacheRestore ?? v.lastCacheRestore
            )
        }
    }

    /// Cancel the active decode for `name` without evicting the loaded
    /// container OR its `BatchEngine`. Every disconnect hook (streaming and
    /// non-streaming) routes here when the client drops; otherwise the server
    /// can keep decoding for a request nobody is still reading.
    ///
    /// This must NOT call `Registry.shutdownEngine`: shutting the engine down
    /// also removes it from the registry, so the next request builds a fresh
    /// `BatchEngine` on the same `ModelContainer`. If the dropped request was
    /// still prefilling, its producer keeps encoding until the next chunk
    /// boundary (prefill cancellation is chunk-granular, vmlx #111) — and two
    /// engines' producers on one container race on the shared GPU command
    /// queue and abort the process ("A command encoder is already encoding to
    /// this command buffer"; 100%-reproducible via disconnect during a
    /// cold-load prefill + immediate retry). Cancelling the wrapper task is
    /// sufficient: it terminates the vmlx stream, which cancels the producer,
    /// while the engine's solo-path guard keeps follow-up requests queued on
    /// the SAME engine until the producer has actually returned.
    func cancelGeneration(name: String) async {
        await cancelActiveGeneration(for: name)
        if let trex = LocalRuntimeBackends.trexText {
            await trex.cancel(modelName: name)
        }
    }

    private func allocateLoadingTaskID() -> UInt64 {
        nextLoadingTaskID &+= 1
        return nextLoadingTaskID
    }

    private func cancelAndDrainLoadingTasks(
        _ records: [(String, LoadingTaskRecord)],
        quit: Bool = false
    ) async {
        guard !records.isEmpty else { return }

        for (name, record) in records {
            if loadingTasks[name]?.id == record.id {
                supersededLoadingTaskIDs.insert(record.id)
            }
            record.task.cancel()
        }

        // The join below (`await record.task.value`) can block for the full
        // remaining weight-materialization of a cold load — Swift
        // cancellation is cooperative and `loadModelContainer` only checks
        // it before/after the MLX load. On the normal eviction path we pay
        // that to disable caching on the superseded holder; at *quit* we
        // skip the join (and the intermediate GPU fence) so a load in
        // progress can't stall process exit. The OS reclaims GPU resources
        // on exit; `clearAll(quit:)` likewise skips all GPU teardown on the
        // quit path and lets the kernel reclaim at `_exit`.
        if !quit {
            for (_, record) in records {
                if let holder = try? await record.task.value,
                    supersededLoadingTaskIDs.contains(record.id)
                {
                    holder.container.disableCaching()
                }
            }
        }

        for (name, record) in records {
            if loadingTasks[name]?.id == record.id {
                loadingTasks.removeValue(forKey: name)
            }
            supersededLoadingTaskIDs.remove(record.id)
        }

        if !quit {
            // Serialize this drain-sync against other GPU producers, same as
            // every other synchronize/clearCache pair in this file. Ungated,
            // it forces `end_encoding` on the shared stream while a gated
            // producer (another model's generation, an image job) is
            // mid-encode — observed null deref in
            // `metal::Device::end_encoding` via `unload`.
            await MetalGate.shared.enterModelTeardown(model: "loading-task-drain")
            Stream.gpu.synchronize()
            Memory.clearCache()
            await MetalGate.shared.exitModelTeardown(model: "loading-task-drain")
        }
    }

    private func cancelLoadingTask(name: String, loadID: UInt64) async {
        guard let record = loadingTasks[name], record.id == loadID else { return }
        await cancelAndDrainLoadingTasks([(name, record)])
    }

    private func finishLoadedContainer(
        name: String,
        holder: SessionHolder,
        loadID: UInt64
    ) async throws -> SessionHolder {
        if let cached = modelCache[name], cached === holder {
            return cached
        }

        guard let loadingRecord = loadingTasks[name],
            loadingRecord.id == loadID,
            !supersededLoadingTaskIDs.contains(loadID)
        else {
            holder.container.disableCaching()
            throw CancellationError()
        }

        do {
            try validateParentRetention(loadingRecord.parentRetention, target: name)
        } catch {
            holder.container.disableCaching()
            loadingTasks.removeValue(forKey: name)
            throw error
        }

        modelCache[name] = holder
        unloadCauses.removeValue(forKey: name)
        chatCloseReleases.remove(name)
        hasLoadedModel = true
        residentMetadata[name] = ResidentMetadata(
            identity: ModelResidencyIdentity(modelName: name, generation: UUID()),
            childOwnershipToken: loadingRecord.childOwnershipToken
        )
        loadingTasks.removeValue(forKey: name)
        SwapPressureMonitor.shared.markLoadCompleted(model: name)
        currentModelName = name
        Memory.cacheLimit = mlxCacheLimit()

        // Publish the cache mutation before the native-MTP warm-up suspends
        // this actor. An unload/model switch may win while that warm-up is
        // running; publishing afterwards would create a newer, stale `.load`
        // revision for a model that is no longer resident.
        genLog.info(
            "loadContainer: loaded \(name, privacy: .public) isVLM=\(holder.isVLM, privacy: .public)"
        )
        publishResidencyChange(reason: .load)

        // Native-MTP bundles historically ran their FIRST request in plain
        // autoregressive mode (the registry's cold-warmup rule), so the one
        // request most users judge a model by silently lost the speculative
        // speedup. Pay both the AR bootstrap and a real verifier warmup here.
        // Use the same bounded allocator window as a visible MTP request so
        // warmup materializes the actual D3 working set, then retain only its
        // most-recently-used portion under the persistent ceiling.
        let warmupRuntime = await getConfig().withPreparedMTP(holder.preparedMTP)
        let warmupStrategy = try? holder.nativeMTPAdmission.requestStrategy(
            loaded: holder.draftStrategy,
            mtp: warmupRuntime.mtp
        )
        let warmupAllocatorWindow = beginGenerationAllocatorWindowIfNeeded(
            holder: holder,
            requestStrategy: warmupStrategy,
            source: "warmup"
        )
        await MLXBatchAdapter.warmupNativeMTPAtLoad(
            modelName: name,
            container: holder.container,
            modelDefaults: holder.generationDefaults,
            draftStrategy: warmupStrategy,
            runtime: warmupRuntime,
            maxBatchSize: InferenceFeatureFlags.mlxBatchEngineMaxBatchSize
        )
        finishGenerationAllocatorWindowIfNeeded(warmupAllocatorWindow, source: "warmup")
        return holder
    }

    /// Unload `name`, blocking until any in-flight generation against this
    /// model has fully released its lease. Idle-policy teardown carries its
    /// exact decision identity; handoff callers may also bound the drain. A
    /// timeout always fails closed with the container and lease intact.
    @discardableResult
    func unload(
        name: String,
        reason: ModelRuntimeResidencyChangeReason = .explicit,
        cause: ModelUnloadCause? = nil,
        idleDecisionID: UInt64? = nil,
        leaseDrainTimeoutSeconds: Double? = nil
    ) async -> Bool {
        guard (reason == .idlePolicy) == (idleDecisionID != nil) else {
            assertionFailure("idlePolicy unloads require one exact decision ID; other unloads require none")
            return false
        }

        if reason != .idlePolicy,
            let teardown = idleResidencyTeardowns[name],
            committedIdleResidencyDecisions[name] == teardown.decisionID
        {
            await teardown.task.value
        }

        guard let key = residentKey(matching: name) else {
            if reason == .idlePolicy, let idleDecisionID {
                guard inFlightIdleResidencyDecisions[name] == idleDecisionID else { return false }
                await ModelResidencyManager.shared.cancel(
                    modelName: name,
                    ownerDecisionID: idleDecisionID
                )
            } else {
                pendingIdleResidencyDecisions.removeValue(forKey: name)
                inFlightIdleResidencyDecisions.removeValue(forKey: name)
                await ModelResidencyManager.shared.cancel(modelName: name)
            }
            await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)
            if let leaseDrainTimeoutSeconds {
                let drained = await ModelLease.shared.waitForZero(
                    name,
                    timeoutSeconds: leaseDrainTimeoutSeconds
                )
                guard drained else {
                    genLog.error(
                        "unload: timed out waiting for lease drain for non-resident \(name, privacy: .public)"
                    )
                    return false
                }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
            if let record = loadingTasks[name] {
                await cancelAndDrainLoadingTasks([(name, record)])
            }
            if let trexRecord = trexLoadingTasks[name] {
                await cancelAndDrainTrexLoadingTask(name: name, record: trexRecord)
            }
            if let trex = LocalRuntimeBackends.trexText {
                let tail = name.split(separator: "/").last.map(String.init) ?? name
                let canonical = ModelManager.findInstalledModel(named: name)?.name
                let trexLiveNames = await trex.residentModelNames()
                let trexTarget = trexLiveNames.first { candidate in
                    candidate == name
                        || (canonical != nil && candidate == canonical)
                        || candidate.caseInsensitiveCompare(name) == .orderedSame
                        || candidate.caseInsensitiveCompare(tail) == .orderedSame
                } ?? name
                let trexHadLive = trexLiveNames.contains(trexTarget)
                let shouldCancelTrex = reason != .handoff && reason != .modelSwitch
                let trexRemoved: Bool
                if trexHadLive || trexResidentModels.contains(trexTarget) || trexLoadingModels.contains(name) {
                    if shouldCancelTrex {
                        await trex.cancel(modelName: trexTarget)
                    }
                    trexRemoved = await trex.unload(
                        modelName: trexTarget,
                        leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
                        cancelActiveWork: shouldCancelTrex
                    )
                    if !trexRemoved, await trex.residentModelNames().contains(trexTarget) {
                        genLog.error(
                            "unload: TREX refused fallback unload for \(trexTarget, privacy: .public) (active lease); keeping resident"
                        )
                        return false
                    }
                } else {
                    trexRemoved = false
                }
                trexLoadingModels.remove(name)
                trexLoadingModels.remove(trexTarget)
                if trexRemoved || trexResidentModels.remove(trexTarget) != nil || trexResidentModels.remove(name) != nil {
                    trexResidentModels.remove(trexTarget)
                    trexResidentModels.remove(name)
                    trexResidentWeights.removeValue(forKey: trexTarget)
                    trexResidentWeights.removeValue(forKey: name)
                    trexKeepCacheInRAMOverride.removeValue(forKey: trexTarget)
                    trexKeepCacheInRAMOverride.removeValue(forKey: name)
                    trexExpertOffloadOverride.removeValue(forKey: trexTarget)
                    trexExpertOffloadOverride.removeValue(forKey: name)
                    residentMetadata.removeValue(forKey: trexTarget)
                    residentMetadata.removeValue(forKey: name)
                    lastUseSource.removeValue(forKey: trexTarget)
                    lastUseSource.removeValue(forKey: name)
                    let releasedByChatClose =
                        chatCloseReleases.remove(trexTarget) != nil || chatCloseReleases.remove(name) != nil
                    if currentModelName == trexTarget || currentModelName == name { currentModelName = nil }
                    SwapPressureMonitor.shared.endEpisodeIfIdle(
                        residentCount: allResidentModelNames.count,
                        unloaded: trexTarget
                    )
                    let resolvedCause = cause ?? ModelUnloadCause(reason, releasedByChatClose: releasedByChatClose)
                    unloadCauses[trexTarget] = resolvedCause
                    publishResidencyChange(reason: reason, idleDecisionID: idleDecisionID)
                }
            }
            return true
        }

        return await unloadClaimed(
            name: key,
            leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
            expectedIdentity: residentMetadata[key]?.identity,
            expectedOwnershipToken: nil,
            reason: reason,
            cause: cause,
            idleDecisionID: idleDecisionID
        )
    }

    private func unloadClaimed(
        name: String,
        leaseDrainTimeoutSeconds: Double?,
        expectedIdentity: ModelResidencyIdentity?,
        expectedOwnershipToken: ModelResidencyOwnershipToken?,
        reason: ModelRuntimeResidencyChangeReason = .handoff,
        cause: ModelUnloadCause? = nil,
        idleDecisionID: UInt64? = nil,
        cancelActiveWork: Bool = true
    ) async -> Bool {
        guard (reason == .idlePolicy) == (idleDecisionID != nil) else { return false }

        if reason != .idlePolicy,
            let teardown = idleResidencyTeardowns[name],
            committedIdleResidencyDecisions[name] == teardown.decisionID
        {
            await teardown.task.value
            guard isResidentInRuntime(name) else { return true }
        }

        if residencyUnloadClaims[name] != nil {
            await withCheckedContinuation { continuation in
                residencyUnloadWaiters[name, default: []].append(continuation)
            }
            guard isResidentInRuntime(name) else { return true }
            return await unloadClaimed(
                name: name,
                leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
                expectedIdentity: expectedIdentity,
                expectedOwnershipToken: expectedOwnershipToken,
                reason: reason,
                cause: cause,
                idleDecisionID: idleDecisionID,
                cancelActiveWork: cancelActiveWork
            )
        }
        if let expectedIdentity,
            residentMetadata[name]?.identity != expectedIdentity
        {
            return false
        }
        if let expectedOwnershipToken,
            residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
        {
            return false
        }

        // Ordinary idle, GC, pressure and other model switches cannot take a
        // parent promised to a running child. Explicit unload/clear/quit remain
        // authoritative and invalidate the child's exact-identity permit.
        if parentRetentions.holds(residentMetadata[name]?.identity),
            reason != .explicit, reason != .settingsClear, reason != .shutdown
        {
            return false
        }

        let claim = UUID()
        residencyUnloadClaims[name] = claim
        defer { finishResidencyUnloadClaim(name: name, claim: claim) }
        let unloadActivityID = UUID()
        await InferenceActivityRegistry.shared.begin(
            id: unloadActivityID,
            modelName: name,
            source: lastUseSource[name] ?? .chatUI,
            sessionID: nil,
            phase: .unloading
        )
        defer {
            Task {
                await InferenceActivityRegistry.shared.finish(id: unloadActivityID)
            }
        }

        if modelCache[name] == nil && trexResidentModels.contains(name) {
            return await unloadClaimedTrex(
                name: name,
                claim: claim,
                leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
                expectedIdentity: expectedIdentity,
                expectedOwnershipToken: expectedOwnershipToken,
                reason: reason,
                cause: cause,
                idleDecisionID: idleDecisionID,
                cancelActiveWork: cancelActiveWork
            )
        }

        if reason == .idlePolicy, let idleDecisionID {
            await ModelResidencyManager.shared.cancel(
                modelName: name,
                ownerDecisionID: idleDecisionID
            )
            if let leaseDrainTimeoutSeconds {
                let drained = await ModelLease.shared.waitForZero(
                    name,
                    timeoutSeconds: leaseDrainTimeoutSeconds
                )
                guard drained else { return false }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
            guard inFlightIdleResidencyDecisions[name] == idleDecisionID else { return false }
            // A handoff owns the child's lifetime across model steps and any
            // explicit warm interval. A stale idle decision cannot take over
            // that cleanup, even after the last generation lease drained.
            guard residentMetadata[name]?.childOwnershipToken == nil else { return false }
            if let expectedIdentity,
                residentMetadata[name]?.identity != expectedIdentity
            {
                return false
            }
            if let expectedOwnershipToken,
                residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
            {
                return false
            }
            await MetalGate.shared.enterModelTeardown(model: name)
            guard inFlightIdleResidencyDecisions[name] == idleDecisionID else {
                await MetalGate.shared.exitModelTeardown(model: name)
                return false
            }
            guard residentMetadata[name]?.childOwnershipToken == nil else {
                await MetalGate.shared.exitModelTeardown(model: name)
                return false
            }
            committedIdleResidencyDecisions[name] = idleDecisionID
            await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)
        } else {
            pendingIdleResidencyDecisions.removeValue(forKey: name)
            inFlightIdleResidencyDecisions.removeValue(forKey: name)
            await ModelResidencyManager.shared.cancel(modelName: name)
            await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)
            // The tracked wrapper owns the ModelLease and releases it only
            // after the vMLX producer has drained. Cancel and await that exact
            // model's wrappers before waiting for zero; the old reverse order
            // left explicit UI unload parked forever behind its own stream.
            if cancelActiveWork && reason != .handoff && reason != .modelSwitch {
                await cancelActiveGeneration(for: name)
            }
            if let leaseDrainTimeoutSeconds {
                let drained = await ModelLease.shared.waitForZero(
                    name,
                    timeoutSeconds: leaseDrainTimeoutSeconds
                )
                guard drained else {
                    genLog.error(
                        "unload: timed out waiting for lease drain for \(name, privacy: .public); model remains resident"
                    )
                    return false
                }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
            if let expectedIdentity,
                residentMetadata[name]?.identity != expectedIdentity
            {
                return false
            }
            if let expectedOwnershipToken,
                residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
            {
                return false
            }
            await MetalGate.shared.enterModelTeardown(model: name)
        }

        guard residencyUnloadClaims[name] == claim else {
            await MetalGate.shared.exitModelTeardown(model: name)
            return false
        }
        if let expectedIdentity,
            residentMetadata[name]?.identity != expectedIdentity
        {
            await MetalGate.shared.exitModelTeardown(model: name)
            return false
        }
        if let expectedOwnershipToken,
            residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
        {
            await MetalGate.shared.exitModelTeardown(model: name)
            return false
        }

        if let record = loadingTasks[name] {
            await cancelAndDrainLoadingTasks([(name, record)])
        }
        let retiredCacheCounters = modelCache[name].flatMap {
            Self.processLifetimeCacheCounters(for: $0)
        }
        let retiredDrafterPath = modelCache[name]?.draftStrategy?.dflash2DrafterPath
        rememberDiskQuotaBeforeUnload(name: name)
        modelCache[name]?.container.disableCaching()

        Stream.gpu.synchronize()
        let didRemove = autoreleasepool {
            let removed = modelCache.removeValue(forKey: name) != nil
            // The resolver strongly owns loaded draft weights independently of
            // the target container. Release that owner only after draining the
            // target and only when no other resident holder shares its bundle.
            if removed, let retiredDrafterPath,
                Self.shouldEvictDFlashDrafter(
                    retiredPath: retiredDrafterPath,
                    residentPaths: modelCache.values.compactMap { $0.draftStrategy?.dflash2DrafterPath })
            {
                DFlash2DrafterResolver.shared.evict(path: retiredDrafterPath)
            }
            return removed
        }
        residentMetadata.removeValue(forKey: name)
        lastUseSource.removeValue(forKey: name)
        let releasedByChatClose = chatCloseReleases.remove(name) != nil
        if currentModelName == name { currentModelName = nil }
        // End of the residency episode once nothing is resident.
        SwapPressureMonitor.shared.endEpisodeIfIdle(residentCount: allResidentModelNames.count, unloaded: name)
        if didRemove {
            let cause = cause ?? ModelUnloadCause(reason, releasedByChatClose: releasedByChatClose)
            unloadCauses[name] = cause
            genLog.info(
                "unload: model=\(name, privacy: .public) reason=\(reason.rawValue, privacy: .public) cause=\(cause.rawValue, privacy: .public)"
            )
            if let retiredCacheCounters {
                await MLXBatchAdapter.Registry.shared.recordRetiredCacheCounters(
                    retiredCacheCounters
                )
            }
            publishResidencyChange(reason: reason, idleDecisionID: idleDecisionID)
        }

        Memory.cacheLimit = mlxCacheLimit()
        Stream.gpu.synchronize()
        Memory.clearCache()
        Stream.gpu.synchronize()
        await MetalGate.shared.exitModelTeardown(model: name)
        return true
    }

    /// Match the resolver's canonical path key, including symlink aliases.
    nonisolated static func shouldEvictDFlashDrafter(
        retiredPath: URL, residentPaths: [URL]
    ) -> Bool {
        let retiredKey = retiredPath.resolvingSymlinksInPath().path
        return !residentPaths.contains { $0.resolvingSymlinksInPath().path == retiredKey }
    }

    /// Remove only the claim generation owned by this caller, then release all
    /// joiners in the same actor turn.
    private func finishResidencyUnloadClaim(name: String, claim: UUID) {
        guard residencyUnloadClaims[name] == claim else { return }
        residencyUnloadClaims.removeValue(forKey: name)
        let waiters = residencyUnloadWaiters.removeValue(forKey: name) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func unloadClaimedTrex(
        name: String,
        claim: UUID,
        leaseDrainTimeoutSeconds: Double?,
        expectedIdentity: ModelResidencyIdentity?,
        expectedOwnershipToken: ModelResidencyOwnershipToken?,
        reason: ModelRuntimeResidencyChangeReason,
        cause: ModelUnloadCause?,
        idleDecisionID: UInt64?,
        cancelActiveWork: Bool = true
    ) async -> Bool {
        let shouldCancelActiveWork = cancelActiveWork && reason != .handoff && reason != .modelSwitch
        if reason == .idlePolicy, let idleDecisionID {
            await ModelResidencyManager.shared.cancel(
                modelName: name,
                ownerDecisionID: idleDecisionID
            )
            if let leaseDrainTimeoutSeconds {
                let drained = await ModelLease.shared.waitForZero(
                    name,
                    timeoutSeconds: leaseDrainTimeoutSeconds
                )
                guard drained else { return false }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
            guard inFlightIdleResidencyDecisions[name] == idleDecisionID else { return false }
            guard residentMetadata[name]?.childOwnershipToken == nil else { return false }
            if let expectedIdentity,
                residentMetadata[name]?.identity != expectedIdentity
            {
                return false
            }
            if let expectedOwnershipToken,
                residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
            {
                return false
            }
            committedIdleResidencyDecisions[name] = idleDecisionID
        } else {
            pendingIdleResidencyDecisions.removeValue(forKey: name)
            inFlightIdleResidencyDecisions.removeValue(forKey: name)
            await ModelResidencyManager.shared.cancel(modelName: name)
            if shouldCancelActiveWork {
                await cancelActiveGeneration(for: name)
                if let trex = LocalRuntimeBackends.trexText {
                    await trex.cancel(modelName: name)
                }
            }
            if let leaseDrainTimeoutSeconds {
                let drained = await ModelLease.shared.waitForZero(
                    name,
                    timeoutSeconds: leaseDrainTimeoutSeconds
                )
                guard drained else {
                    genLog.error(
                        "unload: timed out waiting for lease drain for TREX model \(name, privacy: .public); model remains resident"
                    )
                    return false
                }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
            if let expectedIdentity,
                residentMetadata[name]?.identity != expectedIdentity
            {
                return false
            }
            if let expectedOwnershipToken,
                residentMetadata[name]?.childOwnershipToken != expectedOwnershipToken
            {
                return false
            }
        }

        guard residencyUnloadClaims[name] == claim else { return false }
        if shouldCancelActiveWork, let trexRecord = trexLoadingTasks[name] {
            await cancelAndDrainTrexLoadingTask(name: name, record: trexRecord)
        }
        let trexRemoved = await LocalRuntimeBackends.trexText?.unload(
            modelName: name,
            leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds,
            cancelActiveWork: shouldCancelActiveWork
        ) ?? false
        if !trexRemoved,
            let trex = LocalRuntimeBackends.trexText,
            await trex.residentModelNames().contains(name)
        {
            genLog.error(
                "unload: TREX backend could not drain lease for \(name, privacy: .public); model remains resident"
            )
            return false
        }
        let wasTracked = trexResidentModels.remove(name) != nil
        trexResidentWeights.removeValue(forKey: name)
        trexKeepCacheInRAMOverride.removeValue(forKey: name)
        trexExpertOffloadOverride.removeValue(forKey: name)
        trexLoadingModels.remove(name)
        residentMetadata.removeValue(forKey: name)
        lastUseSource.removeValue(forKey: name)
        let releasedByChatClose = chatCloseReleases.remove(name) != nil
        if currentModelName == name { currentModelName = nil }
        SwapPressureMonitor.shared.endEpisodeIfIdle(
            residentCount: allResidentModelNames.count,
            unloaded: name
        )
        if trexRemoved || wasTracked {
            let resolvedCause = cause ?? ModelUnloadCause(reason, releasedByChatClose: releasedByChatClose)
            unloadCauses[name] = resolvedCause
            genLog.info(
                "unload: trex model=\(name, privacy: .public) reason=\(reason.rawValue, privacy: .public) cause=\(resolvedCause.rawValue, privacy: .public)"
            )
            publishResidencyChange(reason: reason, idleDecisionID: idleDecisionID)
        }
        return true
    }

    private func finishAllResidencyUnloadClaims() {
        residencyUnloadClaims.removeAll()
        let waiters = residencyUnloadWaiters.values.flatMap { $0 }
        residencyUnloadWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Evict `other` for the strict-single-model policy WITHOUT cancelling an
    /// in-flight generation.
    ///
    /// `unload` shuts the model's batch engine down and cancels its tracked
    /// generation task, so calling it on a model that is mid-stream kills the
    /// user's reply — exactly what happened when a second chat window loaded a
    /// different model while the first was still generating. Wait for the
    /// active generation's lease to drain first so it finishes cleanly, then
    /// evict. The wait is bounded so a wedged stream can't block the new load
    /// forever; the lease is always released in the generation task's teardown,
    /// so the timeout is a pure safety valve. The UI enforces one local
    /// generation at a time, so this mainly backstops non-interactive loaders
    /// (server requests, scheduler) and races.
    private func strictEvict(_ other: String) async throws {
        if parentRetentions.holds(residentMetadata[other]?.identity) {
            throw ParentResidencyRetentionError.parentBusy(other)
        }
        if await ModelLease.shared.count(for: other) > 0 {
            genLog.info(
                "loadContainer: deferring strict eviction of \(other, privacy: .public) until in-flight generation drains"
            )
            _ = await ModelLease.shared.waitForZero(other, timeoutSeconds: 300)
        }
        genLog.info("loadContainer: strict eviction of \(other, privacy: .public)")
        guard await unload(name: other, reason: .modelSwitch) || residencyIdentity(named: other) == nil else {
            throw ParentResidencyRetentionError.unloadDidNotComplete(other)
        }
    }

    /// Unloads any loaded model whose name is not in `activeNames`.
    /// Models with active leases (in-flight generations) are also kept; the
    /// per-model `unload` call internally waits for the lease to drop before
    /// freeing buffers, so this method is safe to call with a stale `activeNames`
    /// snapshot — at worst the unload is briefly deferred, never a crash.
    ///
    /// - Parameter skipIfLoadInFlight: for housekeeping callers (residency-switch
    ///   GC). A model that is *loading* is in `loadingTasks`, not yet in
    ///   `modelCache`, and holds no lease — so it is invisible to both the
    ///   `activeNames` snapshot and the lease check, and GC will happily tear
    ///   down the runtime around it. Callers used to guard this by probing
    ///   `hasLoadInFlight()` first, which is check-then-act: the probe returns,
    ///   the actor yields, a load registers, and the GC proceeds anyway.
    ///   Passing `true` moves that decision inside the actor, into the same
    ///   synchronous segment as the `modelCache` read below.
    func unloadModelsNotIn(
        _ activeNames: Set<String>,
        skipIfLoadInFlight: Bool = false,
        cause: ModelUnloadCause = .anotherModel
    ) async {
        if skipIfLoadInFlight, hasLoadInFlight() {
            genLog.info("GC: skipping residency sweep — a model load is in flight")
            return
        }
        let leaseHeld = await ModelLease.shared.activeNames()
        let keep = activeNames.union(leaseHeld)
        let keepLower = Set(keep.map { $0.lowercased() })
        var toUnload: [String] = []
        for name in allResidentModelNames {
            guard !keep.contains(name), !keepLower.contains(name.lowercased()) else { continue }
            guard await ModelLease.shared.count(for: name) == 0 else { continue }
            toUnload.append(name)
        }
        for name in toUnload {
            print("[ModelRuntime] GC: Unloading unused model \(name)")
            await unload(name: name, reason: .modelSwitch, cause: cause)
        }
    }

    /// Why `name` last left memory, while it has not loaded again.
    func lastUnloadCause(of name: String) -> ModelUnloadCause? {
        unloadCauses[name]
    }

    /// Tear down all loaded/loading models and free GPU buffers.
    ///
    /// - Parameter quit: when `true`, every otherwise-unbounded wait is
    ///   capped so a stuck lease or in-flight cold load can't hang app
    ///   termination. The lease drain uses the timed `waitForZero` variant
    ///   and the cold-load drain skips its cooperative join. Callers on the
    ///   normal (settings-change / GC) path leave this `false` for the full,
    ///   correctness-first teardown.
    func clearAll(quit: Bool = false, cause: ModelUnloadCause = .settings) async {
        isClearingAllResidency = true
        defer { isClearingAllResidency = false }
        await ModelResidencyManager.shared.cancelAll()

        // A pre-commit idle teardown may be waiting for the active model lease
        // to drain. Cancel generation wrappers first so that lease can release;
        // awaiting idle teardown tasks before this point can wedge settings
        // clear and app termination behind the very generation they must stop.
        await cancelAllGenerations()
        if let trex = LocalRuntimeBackends.trexText {
            if quit {
                await trex.cancelAllForProcessExit()
            } else {
                await trex.cancel(modelName: nil)
            }
        }
        let idleTeardownTasks = idleResidencyTeardowns.values.map(\.task)
        for task in idleTeardownTasks {
            await task.value
        }

        // With idle teardown serialization settled, wait for every leased
        // model (across both vMLX and TREX) to drain before touching any
        // remaining container.
        var hasStuckLease = false
        for name in allResidentModelNames {
            if quit {
                // Force-proceed fallback: a never-released lease (a producer
                // that ignored cancellation) returns `false` here after the
                // cap instead of hanging the quit chain forever. We record
                // it so we can skip the buffer free below — see the UAF note.
                let drained = await ModelLease.shared.waitForZero(name, timeoutSeconds: 2.0)
                if !drained { hasStuckLease = true }
            } else {
                await ModelLease.shared.waitForZero(name)
            }
        }

        let loadingRecords = loadingTasks.map { ($0.key, $0.value) }
        await cancelAndDrainLoadingTasks(loadingRecords, quit: quit)
        let trexLoadingRecords = trexLoadingTasks.map { ($0.key, $0.value) }
        for (name, record) in trexLoadingRecords {
            await cancelAndDrainTrexLoadingTask(name: name, record: record, quit: quit)
        }

        // Quit-path GPU hazard: the process is about to `_exit(0)`, which
        // reclaims RAM and GPU atomically, so ANY GPU work here is pure risk
        // with no payoff. Freeing buffers or issuing `Stream.gpu.synchronize()`
        // from this teardown thread commits the shared Metal command buffer,
        // and a background producer still submitting on its own thread — an
        // orphaned generation (`BatchEngine.shutdown()` cancels but does not
        // join its producer task), a Rampart PII scan, the memory embedder —
        // then hits `addCompletedHandler: provided after commit call` and
        // aborts the app on quit. `ModelLease` only tracks generations, so a
        // clean lease drain does NOT prove those other producers are idle.
        //
        // So on quit we skip every GPU touch — disable-caching, the
        // buffer-freeing `modelCache.removeAll()`, TREX `unloadAll`/`shutdown`,
        // the synchronize, the cache clear — and let the OS reclaim it.
        // `cancelAllGenerations` + `trex.cancelAllForProcessExit()` already
        // ended the SSE producers and native streams, which is all the quit
        // chain needs; the rest is the kernel's job at `_exit`. The stuck-lease
        // case (a holder that ignored cancellation) takes the same path for the
        // additional use-after-free reason.
        if quit {
            if hasStuckLease {
                genLog.error(
                    "clearAll(quit:) detected a stuck model lease — skipping buffer free; OS will reclaim GPU on exit"
                )
            }
            trexResidentModels.removeAll()
            trexResidentWeights.removeAll()
            trexKeepCacheInRAMOverride.removeAll()
            trexExpertOffloadOverride.removeAll()
            trexLoadingModels.removeAll()
            trexLoadingTasks.removeAll()
            loadingTasks.removeAll()
            supersededLoadingTaskIDs.removeAll()
            lastUseSource.removeAll()
            pendingIdleResidencyDecisions.removeAll()
            inFlightIdleResidencyDecisions.removeAll()
            committedIdleResidencyDecisions.removeAll()
            idleResidencyTeardowns.removeAll()
            residentMetadata.removeAll()
            finishAllResidencyUnloadClaims()
            currentModelName = nil
            cachedConfig = nil
            return
        }

        // Normal (non-quit) TREX unload runs after idle teardowns and leases
        // have drained. `TrexTextBackend.unloadAll` manages its own
        // `MetalGate.enterModelTeardown` fence per model.
        let clearedTrexNames = Array(trexResidentModels)
        if let trex = LocalRuntimeBackends.trexText {
            await trex.unloadAll()
            let remainingTrex = Set(await trex.residentModelNames())
            trexResidentModels = trexResidentModels.intersection(remainingTrex)
            for name in clearedTrexNames where !remainingTrex.contains(name) {
                trexResidentWeights.removeValue(forKey: name)
                trexKeepCacheInRAMOverride.removeValue(forKey: name)
                trexExpertOffloadOverride.removeValue(forKey: name)
            }
            trexLoadingModels.removeAll()
            trexLoadingTasks.removeAll()
        }

        // Normal (non-quit) teardown serializes against other GPU producers via
        // the teardown gate, symmetric with `unload(name:)`. The quit path
        // deliberately skips it: `cancelAllGenerations` already shut every engine
        // down, and blocking on a wedged gate holder must never hang the quit
        // chain (the stuck-lease guard above already chose to let the OS reclaim).
        let shouldTouchMLXGPU = hasLoadedModel || !modelCache.isEmpty
        if shouldTouchMLXGPU { await MetalGate.shared.enterModelTeardown(model: "all-models") }
        var retiredCacheCounters = ProcessLifetimeBatchCounters()
        var hasRetiredCacheCounters = false
        for name in modelCache.keys { rememberDiskQuotaBeforeUnload(name: name) }
        for holder in modelCache.values {
            if let counters = Self.processLifetimeCacheCounters(for: holder) {
                retiredCacheCounters.absorb(counters)
                hasRetiredCacheCounters = true
            }
            holder.container.disableCaching()
        }

        let clearedNames = Set(modelCache.keys).union(clearedTrexNames.filter { !trexResidentModels.contains($0) })
        autoreleasepool {
            modelCache.removeAll()
            // The quit branch returned above without freeing GPU objects.
            // Normal clear drains all holders, so no shared drafter remains.
            if shouldTouchMLXGPU {
                DFlash2DrafterResolver.shared.evictAll()
            }
        }
        chatCloseReleases.removeAll()
        for name in clearedNames.sorted() {
            unloadCauses[name] = cause
            genLog.info("unload: model=\(name, privacy: .public) reason=clearAll cause=\(cause.rawValue, privacy: .public)")
        }
        if hasRetiredCacheCounters {
            await MLXBatchAdapter.Registry.shared.recordRetiredCacheCounters(
                retiredCacheCounters
            )
        }
        lastUseSource.removeAll()
        pendingIdleResidencyDecisions.removeAll()
        inFlightIdleResidencyDecisions.removeAll()
        committedIdleResidencyDecisions.removeAll()
        idleResidencyTeardowns.removeAll()
        residentMetadata.removeAll()
        finishAllResidencyUnloadClaims()
        loadingTasks.removeAll()
        supersededLoadingTaskIDs.removeAll()
        currentModelName = nil
        cachedConfig = nil
        SwapPressureMonitor.shared.endEpisodeIfIdle(residentCount: allResidentModelNames.count)
        publishResidencyChange(reason: quit ? .shutdown : .settingsClear)

        // Guard MLX allocator/GPU calls behind `if hasLoadedModel` so TREX-only
        // sessions never initialize MLX Metal buffers during `clearAll`.
        if hasLoadedModel {
            Memory.cacheLimit = mlxCacheLimit()
            Stream.gpu.synchronize()
            Memory.clearCache()
        }
        if shouldTouchMLXGPU { await MetalGate.shared.exitModelTeardown(model: "all-models") }
    }

    /// Broadcast a value snapshot rather than the actor-owned dictionary so
    /// UI observers can invalidate stale warm indicators without crossing
    /// actor isolation or polling the runtime.
    private func publishResidencyChange(
        reason: ModelRuntimeResidencyChangeReason,
        idleDecisionID: UInt64? = nil
    ) {
        let allNames = Set(modelCache.keys).union(trexResidentModels)
        let snapshot = residencyLedger.record(
            names: Array(allNames),
            reason: reason,
            idleDecisionID: idleDecisionID
        )
        NotificationCenter.default.post(
            name: .modelRuntimeResidencyChanged,
            object: snapshot
        )
    }

    private func currentResidencySnapshot() -> ModelRuntimeResidencySnapshot {
        let allNames = Set(modelCache.keys).union(trexResidentModels)
        return residencyLedger.snapshot(names: Array(allNames))
    }

    private func matchingRuntimeModelName(_ selectedModel: String) -> String? {
        let candidates = allResidentModelNames
            .union(pendingIdleResidencyDecisions.keys)
            .union(inFlightIdleResidencyDecisions.keys)
        if let exact = candidates.first(where: {
            $0.caseInsensitiveCompare(selectedModel) == .orderedSame
        }) {
            return exact
        }
        if let installedName = ModelManager.findInstalledModel(named: selectedModel)?.name,
            let exactInstalled = candidates.first(where: {
                $0.caseInsensitiveCompare(installedName) == .orderedSame
            })
        {
            return exactInstalled
        }

        let selectedTail = selectedModel.split(separator: "/").last.map(String.init) ?? selectedModel
        let tailMatches = candidates.filter { candidate in
            let candidateTail = candidate.split(separator: "/").last.map(String.init) ?? candidate
            return candidate.caseInsensitiveCompare(selectedTail) == .orderedSame
                || candidateTail.caseInsensitiveCompare(selectedTail) == .orderedSame
        }
        // A basename is only safe when it identifies one runtime owner. If
        // multiple installed repos share it, do not cancel either idle timer.
        return tailMatches.count == 1 ? tailMatches.first : nil
    }

    /// A Speculative Decoding change that may alter what a load contains (`ServerController.mtpLoadInputsChanged`,
    /// with every other load input unchanged). Each resident model is judged against its own bundle's launch plan
    /// under `settings` (`SpeculativeLoadFacts.keepsResidentWeights`): a model whose loaded graph already serves the
    /// new selection stays resident and its request strategy follows the new setting (Off (AR) <-> On (Adaptive) on
    /// a DSpark bundle, the untouched default -> an explicit On that loads the same thing); every other model is
    /// unloaded and reloads on its next request, as before. In-flight cold loads resolved their plan under the old
    /// settings and are cancelled, as the full clear did. Returns the number of models unloaded.
    ///
    /// A DSpark drafter that was attached stays attached after Off: requests under Off name no strategy, so vmlx
    /// neither drafts nor verifies with it (the GUI proof's Off turns: `draft=none`, no `[dSpark]` lines). Its
    /// memory (MiniMax-M3.1: ~2.1 GiB) is released with the model; vmlx has no detach call today.
    func applySpeculativeLoadChange(settings: VMLXServerRuntimeSettings) async -> Int {
        let loading = loadingTasks.map { ($0.key, $0.value) }
        if !loading.isEmpty {
            await cancelAndDrainLoadingTasks(loading)
        }
        var unloaded = 0
        for name in Array(modelCache.keys) {
            guard let holder = modelCache[name] else { continue }
            let keep = keepResidentForSpeculativeChange(holder, settings: settings)
            if !keep, await unload(name: name, reason: .settingsClear) {
                unloaded += 1
            }
        }
        if let trex = LocalRuntimeBackends.trexText {
            let backendSpecEnabled = LocalRuntimeBackendStore.shared.settings().trexSpeculation != .off
            let enabled = settings.mtp.mode != .off && backendSpecEnabled
            let specDepth: Int? =
                (enabled && settings.mtp.mode == .forceOn)
                ? settings.mtp.explicitDepth
                : nil
            let toReload = await trex.modelsRequiringReloadForSpeculativeChange(
                speculationEnabled: enabled,
                draftPath: settings.mtp.dflash2DrafterPath,
                specDepth: specDepth
            )
            for name in toReload {
                if await unload(name: name, reason: .settingsClear) {
                    unloaded += 1
                }
            }
        }
        return unloaded
    }

    /// Reconcile one holder against the same bundle plan for both global settings changes
    /// and per-agent request preparation. DSpark can attach to an AR-loaded target lazily;
    /// native graph upgrades and changes of drafter still require eviction.
    private func keepResidentForSpeculativeChange(
        _ holder: SessionHolder, settings: VMLXServerRuntimeSettings
    ) -> Bool {
        var keep = false
        var nextFacts: SpeculativeLoadFacts?
        if let loadedFacts = holder.speculativeLoadFacts, let directory = holder.modelDirectory,
            let plan = try? Self.resolveNativeMTPLaunchPlan(
                modelName: holder.name, modelDirectory: directory, settings: settings)
        {
            let facts = SpeculativeLoadFacts(
                loadConfiguration: plan.loadConfiguration, draftStrategy: plan.draftStrategy)
            nextFacts = facts
            keep = SpeculativeLoadFacts.keepsResidentWeights(loaded: loadedFacts, next: facts)
            if keep {
                let resident = SpeculativeLoadFacts.residentAfterKeptChange(
                    resident: .init(
                        strategy: holder.draftStrategy, admission: holder.nativeMTPAdmission, facts: loadedFacts),
                    next: .init(strategy: plan.draftStrategy, admission: plan.admission, facts: facts))
                holder.draftStrategy = resident.strategy
                holder.nativeMTPAdmission = resident.admission
                holder.speculativeLoadFacts = resident.facts
                holder.nativeMTPStatus = plan.statusLine
                holder.nativeMTPReason = plan.reason
                holder.preparedMTP = AgentSpeculationPolicy.preparedAfterKeptChange(
                    previous: holder.preparedMTP, next: settings.mtp)
            }
        }
        genLog.info(
            "speculativeChange: model=\(holder.name, privacy: .public) decision=\(keep ? "keep" : "reload", privacy: .public) loaded=\(Self.describeSpeculativeLoadFacts(holder.speculativeLoadFacts), privacy: .public) next=\(Self.describeSpeculativeLoadFacts(nextFacts), privacy: .public)"
        )
        return keep
    }

    nonisolated static func describeSpeculativeLoadFacts(_ facts: SpeculativeLoadFacts?) -> String {
        guard let facts else { return "unknown" }
        let strategy = facts.strategy.map { $0.kind + ($0.blockSize.map { ":b\($0)" } ?? "") } ?? "none"
        return "\(strategy)/nativeMTP=\(facts.nativeMTPInGraph)"
    }

    /// Invalidates the cached RuntimeConfig so the next request reads fresh values.
    func invalidateConfig() {
        cachedConfig = nil
    }

    // MARK: - Internals

    /// Apply a saved setting to idle residents too, without requiring another
    /// request. Never load a model here, and never release an active lease.
    func refreshIdleResidencyPolicy() async {
        idleResidencyPolicyRevision &+= 1
        for name in Array(allResidentModelNames) {
            guard await ModelLease.shared.count(for: name) == 0 else { continue }
            guard await markModelActiveForResidency(name) else { continue }
            await scheduleIdleResidency(for: name)
        }
    }

    private func getConfig() async -> RuntimeConfig {
        if let cached = cachedConfig { return cached }
        let cfg = await RuntimeConfig.snapshot()
        cachedConfig = cfg
        return cfg
    }

    /// A generation finishing is not the end of a delegated job. Its owned
    /// model has no chat window, and may be waiting on a tool. The handoff's exact-token cleanup, not the
    /// ordinary chat idle timer, releases it. Sharing the resident with a new
    /// request revokes ownership and restores the configured idle policy.
    ///
    /// A model a running conversation loop holds (`ConversationResidencyHold`: mid-turn, waiting on a tool result or
    /// a permission prompt) is not idle either: no timer runs until the loop exits, and the configured policy then
    /// counts from the loop's end.
    ///
    /// Under `.automatic`, a chat model an open window still uses gets the Idle Limit (typing reloads it), and every
    /// other source keeps no deadline: it is released by memory pressure, eviction, or its run finishing.
    nonisolated static func resolvedIdleResidencyPolicy(
        configured: ModelIdleResidencyPolicy,
        source: RequestSource?,
        referencedByChat: Bool,
        hasHandoffOwner: Bool,
        heldByConversation: Bool = false,
        automaticIdleLimitSeconds: Int? = nil
    ) -> ModelIdleResidencyPolicy {
        if hasHandoffOwner || heldByConversation { return .never }
        guard releasesForReasons(configured), source == .chatUI else { return configured }
        if !referencedByChat { return .immediately }
        if configured == .automatic, let limit = automaticIdleLimitSeconds {
            return .afterSeconds(limit)
        }
        return configured
    }

    /// Policies that release a model when its owner is done (window close, finished run).
    nonisolated static func releasesForReasons(_ policy: ModelIdleResidencyPolicy) -> Bool {
        switch policy {
        case .automatic, .afterSeconds: return true
        case .immediately, .never: return false
        }
    }

    /// How long a model stays loaded after a phone call's turn: on a call the
    /// phone speaks the reply for 15–20 s after the text is done, then the
    /// user answers, so the default 30 s unloaded it before most next turns
    /// and each paid a reload. 3.5 minutes from the turn's end, unless the
    /// configured wait is longer. A user who chose to unload at once, or to
    /// keep models loaded, keeps that choice.
    static let voiceCallResidencySeconds = 210

    nonisolated static func voiceCallIdleResidency(
        _ policy: ModelIdleResidencyPolicy,
        configured: ModelIdleResidencyPolicy
    ) -> ModelIdleResidencyPolicy {
        if configured == .automatic {
            // A call's model stays loaded between turns; the Idle Limit still applies.
            switch policy {
            case .never: return .never
            case .afterSeconds(let seconds): return .afterSeconds(max(seconds, voiceCallResidencySeconds))
            case .immediately, .automatic: return .automatic
            }
        }
        guard case .afterSeconds(let configuredSeconds) = configured else { return policy }
        switch policy {
        case .never: return .never
        case .afterSeconds(let seconds): return .afterSeconds(max(seconds, voiceCallResidencySeconds))
        case .immediately: return .afterSeconds(max(configuredSeconds, voiceCallResidencySeconds))
        case .automatic: return .automatic
        }
    }

    private func scheduleIdleResidency(for modelName: String) async {
        let policyRevision = idleResidencyPolicyRevision
        guard !isClearingAllResidency,
            isResidentInRuntime(modelName),
            await ModelLease.shared.count(for: modelName) == 0
        else { return }
        let configuration = await ServerConfigurationStore.load() ?? ServerConfiguration.default
        let configured = configuration.modelIdleResidencyPolicy
        var referencedByChat = false
        if Self.releasesForReasons(configured), lastUseSource[modelName] == .chatUI {
            referencedByChat = await MainActor.run {
                ChatWindowManager.shared.activeLocalModelNames().contains(modelName)
            }
        }
        guard isResidentInRuntime(modelName),
            await ModelLease.shared.count(for: modelName) == 0
        else { return }
        // A setting may change while either the policy or window snapshot
        // is awaited. Never replace its new timer with a stale policy.
        guard policyRevision == idleResidencyPolicyRevision else { return }
        let hasHandoffOwner =
            residentMetadata[modelName]?.childOwnershipToken != nil
            || parentRetentions.holds(residentMetadata[modelName]?.identity)
        let heldByConversation = conversationHolds.holds(modelName)
        let resolved = Self.resolvedIdleResidencyPolicy(
            configured: configured,
            source: lastUseSource[modelName],
            referencedByChat: referencedByChat,
            hasHandoffOwner: hasHandoffOwner,
            heldByConversation: heldByConversation,
            automaticIdleLimitSeconds: configuration.modelAutomaticIdleLimitSeconds
        )
        let policy =
            isOnVoiceCall(modelName)
            ? Self.voiceCallIdleResidency(resolved, configured: configured) : resolved
        // A fresh decision: a chat with no open window releases at once.
        if policy == .immediately, configured != .immediately {
            chatCloseReleases.insert(modelName)
        } else {
            chatCloseReleases.remove(modelName)
        }
        genLog.info(
            "idleResidency: model=\(modelName, privacy: .public) policy=\(String(describing: policy), privacy: .public) handoffOwned=\(hasHandoffOwner, privacy: .public) chatReferenced=\(referencedByChat, privacy: .public) conversationHeld=\(heldByConversation, privacy: .public)"
        )
        if case .never = policy {
            pendingIdleResidencyDecisions.removeValue(forKey: modelName)
            await ModelResidencyManager.shared.scheduleIdleUnload(
                modelName: modelName,
                policy: policy,
                unload: { _ in },
                leaseCount: { name in await ModelLease.shared.count(for: name) },
                isResident: { name in await ModelRuntime.shared.isResident(name: name) }
            )
            return
        }

        nextIdleResidencyDecisionID &+= 1
        let idleDecisionID = nextIdleResidencyDecisionID
        pendingIdleResidencyDecisions[modelName] = idleDecisionID
        await ModelResidencyManager.shared.scheduleIdleUnload(
            modelName: modelName,
            policy: policy,
            ownerDecisionID: idleDecisionID,
            unload: { name in
                await ModelRuntime.shared.performIdleUnloadIfCurrent(
                    name: name,
                    decisionID: idleDecisionID
                )
            },
            leaseCount: { name in await ModelLease.shared.count(for: name) },
            isResident: { name in await ModelRuntime.shared.isResident(name: name) }
        )

        // `ModelRuntime` is reentrant across the manager actor hop. If a new
        // generation/focus/schedule replaced this decision meanwhile, remove
        // only the stale manager entry that this call may just have installed.
        if pendingIdleResidencyDecisions[modelName] != idleDecisionID {
            await ModelResidencyManager.shared.cancel(
                modelName: modelName,
                ownerDecisionID: idleDecisionID
            )
        }
    }

    /// Cancel a pre-commit idle decision, or wait for an already-committed
    /// teardown before allowing the caller to touch/load the model again.
    /// Returns whether the old container is still resident after that gate.
    @discardableResult
    private func markModelActiveForResidency(_ modelName: String) async -> Bool {
        pendingIdleResidencyDecisions.removeValue(forKey: modelName)
        if let teardown = idleResidencyTeardowns[modelName],
            committedIdleResidencyDecisions[modelName] == teardown.decisionID
        {
            await teardown.task.value
        } else {
            inFlightIdleResidencyDecisions.removeValue(forKey: modelName)
        }
        await ModelResidencyManager.shared.markActive(modelName: modelName)
        return isResidentInRuntime(modelName)
    }

    fileprivate func performIdleUnloadIfCurrent(
        name: String,
        decisionID: UInt64
    ) async {
        guard pendingIdleResidencyDecisions[name] == decisionID else { return }
        pendingIdleResidencyDecisions.removeValue(forKey: name)
        inFlightIdleResidencyDecisions[name] = decisionID
        let task = Task { [weak self] in
            guard let self else { return }
            await self.unload(name: name, reason: .idlePolicy, idleDecisionID: decisionID)
            await self.finishIdleResidencyTeardown(name: name, decisionID: decisionID)
        }
        idleResidencyTeardowns[name] = IdleResidencyTeardown(
            decisionID: decisionID,
            task: task
        )
        await task.value
    }

    private func finishIdleResidencyTeardown(name: String, decisionID: UInt64) {
        if inFlightIdleResidencyDecisions[name] == decisionID {
            inFlightIdleResidencyDecisions.removeValue(forKey: name)
        }
        if committedIdleResidencyDecisions[name] == decisionID {
            committedIdleResidencyDecisions.removeValue(forKey: name)
        }
        if idleResidencyTeardowns[name]?.decisionID == decisionID {
            idleResidencyTeardowns.removeValue(forKey: name)
        }
    }

    /// MLX freed-buffer cache limit sized for intermediate activation reuse.
    /// Scales with model weight size (larger models have larger activations)
    /// and is capped by a fraction of system RAM. Returns 0 when idle.
    private func mlxCacheLimit() -> Int {
        guard !modelCache.isEmpty else { return 0 }
        let systemRAM = Int(MLXLMCommon.HostPhysicalMemory.bytes)
        let totalWeights = Int(modelCache.values.reduce(Int64(0)) { $0 + $1.weightsSizeBytes })
        let byModel = max(totalWeights / 4, 1 * 1024 * 1024 * 1024)
        let bySystem = min(systemRAM / 8, 8 * 1024 * 1024 * 1024)
        var dynamicLimit = min(byModel, bySystem)
        // On <= 24 GiB Macs with tight GPU working-set headroom (e.g., 9.5–10 GB model on
        // a 16 GB Mac where recommendedMaxWorkingSetSize is ~10.67 GiB), bound the freed
        // buffer pool to half the remaining working-set headroom (floored at 256 MiB —
        // ample for B=1 decode intermediate reuse) so dead Metal buffers don't trigger swap.
        // 32–192 GB Macs and small models with >= 4 GiB headroom keep full defaults verbatim.
        if systemRAM <= 24 * 1024 * 1024 * 1024 {
            let wsBytes = MLXLMCommon.MLXAllocatorPolicy.recommendedWorkingSetBytes
            let wsHeadroom = max(0, wsBytes - totalWeights)
            if wsHeadroom < 4 * 1024 * 1024 * 1024 {
                dynamicLimit = min(dynamicLimit, max(256 * 1024 * 1024, wsHeadroom / 2))
            }
        }
        return Self.effectiveMLXCacheLimit(
            dynamicLimit: dynamicLimit,
            configuredLimits: allocatorCacheCaps()
        )
    }

    /// MLX owns one pool shared by all resident models. Reserve each admitted
    /// working set once, then limit buffer reuse to the remaining process budget.
    /// This does not lower Memory.memoryLimit or evict live weights/KV tensors.
    private func allocatorCacheCaps(including holder: SessionHolder? = nil) -> [Int?] {
        var residents = Array(modelCache.values)
        if let holder, !residents.contains(where: { $0 === holder }) {
            residents.append(holder)
        }
        let totalWeights = Int(residents.reduce(Int64(0)) { $0 + $1.weightsSizeBytes })
        let floorBytes = Self.effectiveAdmittedAllocatorScratchFloorBytes(residentWeightsBytes: totalWeights)
        return residents.map(\.allocatorCacheLimitBytes) + [Self.allocatorCacheCapFromHeadroom(
            Self.allocatorCacheBudgetHeadroom(
                workingSets: residents.map(\.admittedWorkingSetBytes),
                budgets: residents.map(\.admittedLoadBudgetBytes)
            ),
            floorBytes: floorBytes
        )]
    }

    /// The admitted working set already prices a scratch floor
    /// (`estimatedMemorySafetyWorkingSetBytes`: ≥ 2 GiB for load/activation/
    /// allocator scratch), and MLX's freed-buffer pool IS where that scratch
    /// lives. So the remaining-budget clamp may shrink the pool, but never
    /// below that already-admitted floor. Without the floor a large model whose
    /// estimate meets the budget got a 0-byte pool: every decode step
    /// re-allocated every intermediate and paid a Metal residency commit
    /// (`ResidencySets::insert` → IOGPUResourceGroupUpdateResources) per buffer.
    /// Measured live on Qwen3.8 Flash-Next JANG_4S under Safe Auto: 31.4 ms per
    /// target forward vs 21.6 ms with a working pool (same build, same prompt).
    nonisolated static let admittedAllocatorScratchFloorBytes = 2 << 30

    nonisolated static func effectiveAdmittedAllocatorScratchFloorBytes(
        physicalMemoryBytes: UInt64 = MLXLMCommon.HostPhysicalMemory.bytes,
        residentWeightsBytes: Int = 0
    ) -> Int {
        guard physicalMemoryBytes <= (24 << 30), residentWeightsBytes > 0 else {
            return admittedAllocatorScratchFloorBytes
        }
        let hostEstimatedWS = Int(Double(physicalMemoryBytes) * 0.67)
        let wsBytes = min(MLXLMCommon.MLXAllocatorPolicy.recommendedWorkingSetBytes, hostEstimatedWS)
        let wsHeadroom = max(0, wsBytes - residentWeightsBytes)
        guard wsHeadroom < (4 << 30) else { return admittedAllocatorScratchFloorBytes }
        return min(admittedAllocatorScratchFloorBytes, max(256 << 20, wsHeadroom / 2))
    }

    nonisolated static func allocatorCacheCapFromHeadroom(
        _ headroom: Int?,
        floorBytes: Int = admittedAllocatorScratchFloorBytes
    ) -> Int? {
        headroom.map { max($0, floorBytes) }
    }

    nonisolated static func allocatorCacheBudgetHeadroom(
        workingSets: [UInt64?],
        budgets: [UInt64?]
    ) -> Int? {
        // An unbounded plan has no capacity clamp. Unknown estimates retain the
        // existing dynamic policy; strict admission rejects them before load.
        guard let budget = budgets.compactMap({ $0 }).min() else { return nil }
        var reserved: UInt64 = 0
        for estimate in workingSets {
            guard let estimate else { return nil }
            let sum = reserved.addingReportingOverflow(estimate)
            guard !sum.overflow else { return 0 }
            reserved = sum.partialValue
        }
        guard budget > reserved else { return 0 }
        return Int(min(UInt64(Int.max), budget - reserved))
    }

    /// Request-owned decision weights are not SessionHolders. Price their active allocator
    /// alongside registered residents using the same explicit caps and admitted scratch policy.
    func decisionAllocatorCacheLimit(weightsBytes: Int64, workingSetBytes: UInt64?, budgetBytes: UInt64?,
        physicalMemoryBytes: UInt64, explicitAllocatorBytes: UInt64?) -> Int {
        let residents = Array(modelCache.values)
        let headroom = Self.allocatorCacheBudgetHeadroom(
            workingSets: residents.map(\.admittedWorkingSetBytes) + [workingSetBytes],
            budgets: residents.map(\.admittedLoadBudgetBytes) + [budgetBytes])
        return DecisionService.allocatorReuseLimit(weightsBytes: weightsBytes,
            physicalMemoryBytes: physicalMemoryBytes, admittedMemoryLimit: Memory.memoryLimit,
            budgetHeadroom: headroom, explicitAllocatorBytes: explicitAllocatorBytes,
            residentCaps: residents.map(\.allocatorCacheLimitBytes))
    }

    /// Native MTP, DFlash2/DSpark, and plain affine DSV4 all keep large decode
    /// intermediates live across repeated forwards. A tiny persistent MLX reuse
    /// cache makes those buffers churn without lowering physical footprint. This
    /// decision is based on the resolved runtime path, not a model-name allowlist.
    nonisolated static func requiresAdmittedMLXAllocatorCeiling(
        isPlainDeepseekV4AffineJANG: Bool,
        usesNativeMTP: Bool,
        usesDFlash2: Bool = false
    ) -> Bool {
        isPlainDeepseekV4AffineJANG || usesNativeMTP || usesDFlash2
    }

    /// Persistent, idle-between-requests MLX freed-buffer ceiling. It must
    /// honor the user-visible cap: retaining the full load-admission budget in
    /// a server process caused Qwen3.8 2L to grow from ~51 GiB to ~91 GiB over
    /// a handful of API/chat/tool turns.
    nonisolated static func effectiveMLXCacheLimit(
        dynamicLimit: Int,
        configuredLimits: [Int?]
    ) -> Int {
        guard dynamicLimit > 0 else { return 0 }
        guard let configuredLimit = configuredLimits.compactMap({ $0 }).min() else {
            return dynamicLimit
        }
        return min(dynamicLimit, max(0, configuredLimit))
    }

    /// The numeric allocator override a session holder carries is one the user
    /// explicitly typed into Memory Safety. Separately, the admitted working set
    /// must leave room for buffer reuse within the total budget. The *profile
    /// defaults* (Safe Auto and Strict both resolve the allocator cap to a
    /// fixed 128 MiB) must not override the weight-scaled `mlxCacheLimit()`
    /// dynamic limit: past roughly 13k tokens of context a 128 MiB
    /// freed-buffer pool cannot hold even one KV-sized decode intermediate,
    /// so recycling silently stops and every decoded token pays fresh
    /// zero-filled page allocation. Measured on Raptor 8B-A1B (same build,
    /// same machine, single-variable A/B): decode 14.4 tok/s at 17.7k
    /// context under the profile cap vs 47.7-52 tok/s at 14k with a working
    /// pool; per-tool-step delta-prefill 1.3-3.0 s vs 0.3-0.5 s. The
    /// dynamic limit stays bounded (weights/4, capped at RAM/8 and 8 GiB),
    /// so the Qwen3.8 RSS-creep protection above is preserved.
    nonisolated static func explicitAllocatorCacheLimitBytes(
        customAllocatorCacheBytes: UInt64?
    ) -> Int? {
        customAllocatorCacheBytes.map { Int(min(UInt64(Int.max), $0)) }
    }

    /// Decode-time ceiling. Native MTP / affine DSV4 may reuse large
    /// intermediates while a request is active, but the allocator pool must
    /// never be allowed to consume the entire load-admission budget. That
    /// budget includes weights, KV, framework state and OS headroom; treating
    /// it as a freed-buffer allowance let a 21 GiB Qwen bundle peak near
    /// 91 GiB during richer chat/tool turns.
    ///
    /// The active reuse allowance is therefore bounded twice:
    /// - one third of the resident model's on-disk weight bytes (activation
    ///   demand scales with model shape, not total machine RAM); and
    /// - one eighth of physical RAM, capped at 16 GiB (small Macs retain
    ///   proportionally less, while large Macs do not turn spare RAM into an
    ///   unbounded allocator pool).
    ///
    /// The selected reuse target never exceeds the admitted budget or an
    /// explicit user maximum. Native pooled occupancy can cross that target
    /// until the next allocation trims it. A profile's default load allowance
    /// is not an explicit user maximum and must not disable dynamic reuse.
    nonisolated static func effectiveGenerationMLXCacheLimit(
        persistentLimit: Int,
        admittedMemoryLimit: Int,
        modelWeightsBytes: Int64,
        physicalMemoryBytes: UInt64,
        requiresAdmittedCeiling: Bool,
        configuredLimits: [Int?] = []
    ) -> Int {
        guard requiresAdmittedCeiling else {
            return effectiveMLXCacheLimit(dynamicLimit: persistentLimit, configuredLimits: configuredLimits)
        }
        let gib = Int64(1024 * 1024 * 1024)
        let weightScaled = max(gib, max(0, modelWeightsBytes) / 3)
        let systemScaled = min(Int64(16) * gib, Int64(physicalMemoryBytes / 8))
        let boundedReuse = max(0, min(weightScaled, systemScaled))
        let admitted = max(0, Int64(admittedMemoryLimit))
        let persistent = max(0, Int64(persistentLimit))
        let dynamicLimit = Int(min(Int64(Int.max), min(admitted, max(persistent, boundedReuse))))
        return effectiveMLXCacheLimit(dynamicLimit: dynamicLimit, configuredLimits: configuredLimits)
    }

    private func beginGenerationAllocatorWindowIfNeeded(
        holder: SessionHolder,
        requestStrategy: MLXLMCommon.DraftStrategy?,
        source: StaticString
    ) -> ModelRuntimeGenerationAllocatorWindows.Token? {
        let usesAdmittedCeiling = Self.requiresAdmittedMLXAllocatorCeiling(
            isPlainDeepseekV4AffineJANG: holder.requiresAdmittedMLXAllocatorCeiling,
            usesNativeMTP: requestStrategy?.usesNativeMTP == true,
            usesDFlash2: requestStrategy?.usesDFlash2 == true || requestStrategy?.usesDSpark == true
        )
        guard usesAdmittedCeiling else {
            if PrefillDebugLog.shared.isEnabled {
                PrefillDebugLog.shared.log(
                    "==ALLOC-WINDOW event=begin source=\(source) token=nil activeCount=\(generationAllocatorWindows.count)")
            }
            return nil
        }
        let window = generationAllocatorWindows.begin()
        Memory.cacheLimit = generationAllocatorCacheLimit(holder: holder, requestStrategy: requestStrategy)
        if PrefillDebugLog.shared.isEnabled {
            PrefillDebugLog.shared.log(
                "==ALLOC-WINDOW event=begin source=\(source) token=\(window.diagnosticID) activeCount=\(generationAllocatorWindows.count)")
        }
        return window
    }

    /// Shared by generation and resident-child admission. The allocator is
    /// process-wide, so price its full prospective ceiling once per wave.
    private func generationAllocatorCacheLimit(
        holder: SessionHolder,
        requestStrategy: MLXLMCommon.DraftStrategy?
    ) -> Int {
        Self.effectiveGenerationMLXCacheLimit(
            persistentLimit: mlxCacheLimit(),
            admittedMemoryLimit: Memory.memoryLimit,
            modelWeightsBytes: holder.weightsSizeBytes,
            physicalMemoryBytes: MLXLMCommon.HostPhysicalMemory.bytes,
            requiresAdmittedCeiling: Self.requiresAdmittedMLXAllocatorCeiling(
                isPlainDeepseekV4AffineJANG: holder.requiresAdmittedMLXAllocatorCeiling,
                usesNativeMTP: requestStrategy?.usesNativeMTP == true,
                usesDFlash2: requestStrategy?.usesDFlash2 == true || requestStrategy?.usesDSpark == true
            ),
            // MLX has one process-wide pool. Include every resident's explicit
            // maximum, plus the holder while it is being published/warmed.
            configuredLimits: allocatorCacheCaps(including: holder)
        )
    }

    private func finishGenerationAllocatorWindowIfNeeded(
        _ window: ModelRuntimeGenerationAllocatorWindows.Token?,
        source: StaticString
    ) {
        var restored = false
        let accepted = generationAllocatorWindows.finish(window) {
            // Only the request's first cleanup can reach this restoration.
            // The adapter invokes it before releasing its generation gate;
            // the outer completion/error fallback is then an ownership no-op.
            // Preserve the fallback for requests that fail before producing a stream.
            // Resident weights, KV and disk/SSM companion state stay untouched.
            // Only purge the freed-buffer pool when generation left cached buffers
            // above the persistent idle limit; otherwise retain the warm pool so
            // back-to-back turns avoid cold Metal residency-commit churn while keeping
            // idle RAM strictly bounded on all memory tiers.
            let persistentLimit = mlxCacheLimit()
            Memory.cacheLimit = persistentLimit
            if Memory.cacheMemory > persistentLimit {
                Stream.gpu.synchronize()
                Memory.clearCache()
            }
            restored = true
        }
        if PrefillDebugLog.shared.isEnabled {
            let result = accepted ? "accepted" : (window == nil ? "inactive" : "duplicate")
            PrefillDebugLog.shared.log(
                "==ALLOC-WINDOW event=finish source=\(source) token=\(window?.diagnosticID ?? "nil") result=\(result) restored=\(restored) activeCount=\(generationAllocatorWindows.count)")
        }
    }

    /// Flexible-mode resident-weights soft cap. Also read by
    /// `SubagentResidency`'s coexistence gate, which must stay under it —
    /// loading past this triggers `unloadForFlexibleResidentBudget`'s own
    /// eviction, which would evict the orchestrator with no restore lease.
    static func flexibleResidentBudgetBytes(
        physicalMemoryBytes: Int64 = Int64(ProcessInfo.processInfo.physicalMemory),
        automaticMemoryLimitsDisabled: Bool =
            ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled()
    ) -> Int64 {
        if automaticMemoryLimitsDisabled {
            return .max
        }
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        return Int64(Double(physicalMemoryBytes) * thresholds.soft)
    }

    /// Snapshot of the most recent pre-load RAM feasibility assessment.
    public struct RAMFeasibility: Sendable, Equatable {
        public enum Verdict: String, Sendable, Equatable {
            /// Comfortably within budget.
            case ok
            /// Above the soft (warn) threshold but below the hard ceiling —
            /// loaded anyway, but resident pressure is high.
            case tight
            /// Reserved for explicit future policy refusals. RAM pressure
            /// alone is advisory and should not set this verdict.
            case refused
        }
        public let modelName: String
        public let verdict: Verdict
        public let incomingWeightsBytes: Int64
        public let incomingLoadFootprintBytes: Int64
        public let residentWeightsBytes: Int64
        public let kvHeadroomBytes: Int64
        public let projectedBytes: Int64
        public let physicalMemoryBytes: Int64
        public let availableMemoryBytes: Int64
        public let requiredAvailableBytes: Int64
        public let softLimitBytes: Int64
        public let hardLimitBytes: Int64
        public let automaticMemoryLimitsDisabled: Bool
        /// What Metal will actually keep resident on this machine. Zero when
        /// it can't be determined.
        public let gpuBudgetBytes: Int64
        public let timestamp: Date

        /// Whether the estimated load footprint exceeds the recommended GPU
        /// working set. This diagnostic is not evidence of actual paging or
        /// decode cost, and it does not drive a composer warning.
        ///
        /// Judged on the **weights**, not weights + KV headroom. The weights
        /// are what must stay resident for every decode step; the KV cache
        /// grows lazily under its own cap and is evictable. Charging the
        /// worst-case KV allowance against the working set is what made a
        /// 94 GiB pack that loads and decodes normally on a 128 GB Mac report
        /// as needing 128 GB.
        public var exceedsGPUBudget: Bool {
            gpuBudgetBytes > 0 && incomingLoadFootprintBytes > gpuBudgetBytes
        }

        /// Legacy diagnostic classification; no composer warning consumes it.
        public enum LoadPressureSeverity: String, Sendable, Equatable {
            /// Estimate within the diagnostic thresholds.
            case none
            /// Elevated estimate, not a user acknowledgement gate.
            case warn
            /// High-risk estimate (legacy case name). Independent runtime
            /// admission still applies.
            case block
        }

        /// Maps the assessment to diagnostic severity, not a runtime refusal
        /// or UI confirmation. Runtime admission owns the actual load policy.
        public var loadPressureSeverity: LoadPressureSeverity {
            // Judge the hard ceiling on the resident working set (weights of
            // everything resident plus the incoming footprint), NOT on the
            // worst-case KV headroom: KV grows lazily under its own runtime
            // cap and is evictable, exactly as `exceedsGPUBudget` documents
            // below. Charging the full KV allowance here disabled the send
            // button for a 94 GiB pack that loads and decodes normally on a
            // 128 GB Mac (the projection claimed it "needs 128.3 GB"). The
            // hard limit already embeds headroom below physical memory, so
            // no extra margin is added on top.
            let residentProjection = projectedBytes - kvHeadroomBytes
            if residentProjection > hardLimitBytes
                || incomingLoadFootprintBytes > physicalMemoryBytes
            {
                return automaticMemoryLimitsDisabled ? .warn : .block
            }
            // A working set past the GPU budget gets paged even on an
            // otherwise idle Mac, so it warns no matter how much RAM happens
            // to be free.
            if exceedsGPUBudget { return .warn }
            // Only the model's own size relative to the machine warrants a
            // banner. Deliberately *not* `verdict != .ok`: the verdict also
            // goes `.tight` on `lowAvailable`, and on macOS free pages are
            // nearly always scarce — the compressor and file cache give the
            // memory back on demand. Warning on that popped a disclaimer at
            // every launch for models that fit with room to spare.
            if projectedBytes > softLimitBytes { return .warn }
            return .none
        }
    }

    public struct MemorySafetyLoadDecision: Sendable, Equatable {
        public let modelName: String
        public let estimatedWorkingSetBytes: UInt64?
        public let resolvedLoadBudgetBytes: UInt64?
        public let allowed: Bool
        public let displaySummary: String
        public let useMmapSafetensors: Bool
        public let blockingIssues: [String]
        public let timestamp: Date

        func refusingHostCapacity(_ message: String) -> Self {
            Self(modelName: modelName, estimatedWorkingSetBytes: estimatedWorkingSetBytes,
                resolvedLoadBudgetBytes: resolvedLoadBudgetBytes, allowed: false,
                displaySummary: displaySummary, useMmapSafetensors: useMmapSafetensors,
                blockingIssues: blockingIssues + ["host.reclaimableMemory: \(message)"],
                timestamp: Date())
        }
    }

    /// Estimated KV-cache + activation headroom an incoming load needs beyond
    /// its static weights.
    ///
    /// Prefer config-derived KV sizing when the bundle exposes enough
    /// architecture metadata. Hybrid JANGTQ rows such as NemotronH carry a
    /// small number of attention layers but very large routed-expert weight
    /// shards, so a flat percentage of safetensors bytes can overestimate KV
    /// by tens of GB and refuse a load before vMLX's mmap-backed loader can
    /// prove the real footprint. If the config is missing or unfamiliar,
    /// fall back to the existing conservative percentage estimate.
    static func estimatedKVHeadroomBytes(
        forWeights weights: Int64,
        modelDirectory: URL? = nil,
        modelName: String? = nil,
        kvRetentionCap: Int? = ServerRuntimeSettingsStore.resolvedKVRetentionCap(),
        requestPositionLimit: Int? = nil
    ) -> Int64 {
        if let knownHeadroom = Self.knownMiMoOrN2JANGTQKVHeadroomBytes(modelName: modelName) {
            return knownHeadroom
        }
        if let modelDirectory,
            let architectureHeadroom = estimatedArchitectureKVHeadroomBytes(
                at: modelDirectory,
                kvRetentionCap: kvRetentionCap,
                requestPositionLimit: requestPositionLimit
            )
        {
            return architectureHeadroom
        }
        if let modelName, ModelFamilyNames.isNemotronThinkingFamily(modelName) {
            // Nemotron 3 Ultra JANGTQ is a hybrid model with only a small
            // attention KV footprint relative to routed-expert weights. Keep
            // the fallback architecture-scoped so a slow external volume
            // cannot force the generic 20% disk-size estimate and reject load.
            return 4 * 1024 * 1024 * 1024
        }
        let scaled = Int64(Double(weights) * 0.20)
        let floor: Int64 = 512 * 1024 * 1024
        return max(scaled, floor)
    }

    private static func knownMiMoOrN2JANGTQKVHeadroomBytes(modelName: String?) -> Int64? {
        guard let modelName else { return nil }
        let normalized =
            modelName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard normalized.contains("jangtq") else { return nil }
        if normalized.contains("mimo-v2.5") {
            return 512 * 1024 * 1024
        }
        if normalized.contains("nex-n2-pro") {
            return 4 * 1024 * 1024 * 1024
        }
        return nil
    }

    private static func estimatedArchitectureKVHeadroomBytes(
        at directory: URL,
        kvRetentionCap: Int?,
        requestPositionLimit: Int? = nil
    ) -> Int64? {
        let configURL = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
            let rawConfig = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        // VLM wrappers (gemma4_unified, qwen3_5 VL packs) nest the decoder
        // under `text_config` and keep NOTHING layer-shaped at the top level.
        // Reading only the top level made this whole function return nil for
        // those families, silently downgrading them to the 20%-of-weights
        // fallback — which under-priced Gemma-12B KV ~3x at a 64K cap.
        let config = resolvedDecoderConfig(rawConfig)

        let layerMix = attentionLayerMix(in: config)
        let attentionLayers = layerMix.fullAttention + layerMix.slidingAttention
        let hiddenLayers = intValue(config["num_hidden_layers"]) ?? 0
        guard attentionLayers > 0, hiddenLayers > 0 else { return nil }

        let kvHeads =
            intValue(config["num_key_value_heads"])
            ?? intValue(config["num_kv_heads"])
            ?? intValue(config["n_kv_heads"])
            ?? intValue(config["num_attention_heads"])
            ?? intValue(config["n_heads"])
        let headDim =
            intValue(config["head_dim"])
            ?? intValue(config["kv_channels"])
            ?? {
                guard let hidden = intValue(config["hidden_size"]),
                    let heads = intValue(config["num_attention_heads"]) ?? intValue(config["n_heads"]),
                    heads > 0
                else { return nil }
                return hidden / heads
            }()
        // The KV cache never grows past the server's configured cap, and it
        // grows lazily — vmlx allocates in steps as the conversation extends,
        // it does not preallocate the model's theoretical window. Budgeting
        // the declared `max_position_embeddings` therefore invents memory the
        // load will never touch: Hy3 advertises 262144 positions, which prices
        // its KV at 80 GiB and made a 94 GiB pack look like it needed 128 GB
        // on a 128 GB Mac — a model that in fact loads and decodes fine. Cap
        // the estimate at the KV limit the runtime will actually enforce.
        // A whole-model sliding-window clamp is only correct when the config
        // does not declare a per-layer mix: MiMo-style families slide in every
        // layer, but Gemma4 declares `layer_types` with 8 FULL-attention
        // layers among 40 sliding ones — clamping those 8 to the 1K window
        // would under-price exactly the layers that hold the long context.
        let wholeModelWindowClamp =
            layerMix.declaredPerLayer ? nil : effectiveKVPositionBudget(config: config)
        let declaredPositions =
            wholeModelWindowClamp
            ?? intValue(config["max_position_embeddings"])
            ?? intValue(config["max_sequence_length"])
            ?? intValue(config["seq_length"])
            ?? 32768
        // Price the same RESOLVED Memory Safety/cache policy that a newly
        // loaded coordinator receives. The old raw-field lookup used 8K when
        // the saved override was blank even though Safe Auto actually loaded
        // a 64K cap, materially under-reporting projected KV headroom.
        let maxPositions =
            requestPositionLimit
            ?? kvRetentionCap.map { min(declaredPositions, max($0, 4096)) }
            ?? declaredPositions
        guard let kvHeads, let headDim, kvHeads > 0, headDim > 0, maxPositions > 0 else {
            return nil
        }

        let dtypeBytes = cacheElementByteWidth(config: config)
        // Per-token cache dims for one attention layer. MLA families
        // (DeepSeek/Bailing) materialize per-head keys of (nope + rope) dims
        // and values of `v_head_dim` — pricing them as symmetric K/V of
        // `head_dim` misses the 192-dim keys Raptor actually caches.
        let perTokenCacheDims: Int64
        if let nope = intValue(config["qk_nope_head_dim"]),
            let rope = intValue(config["qk_rope_head_dim"]),
            let vDim = intValue(config["v_head_dim"]),
            let heads = intValue(config["num_attention_heads"]),
            nope > 0, vDim > 0, heads > 0
        {
            perTokenCacheDims = Int64(heads) * Int64(nope + rope + vDim)
        } else if stringValue(config["model_type"]) == "mimo_v2",
            stringValue(config["attention_projection_layout"]) == "fused_qkv" {
            let slidingHeads = intValue(config["swa_num_key_value_heads"]) ?? kvHeads
            let slidingKey = intValue(config["swa_head_dim"]) ?? headDim
            let slidingValue = intValue(config["swa_v_head_dim"]) ?? slidingKey
            perTokenCacheDims = Int64(slidingHeads) * Int64(slidingKey + slidingValue)
        } else {
            perTokenCacheDims = 2 * Int64(kvHeads) * Int64(headDim)
        }
        // Sliding-window layers never hold more than the window; pricing them
        // at the full retention cap turned Gemma's 40 sliding layers into
        // phantom gigabytes while the nested-config bug simultaneously hid
        // the 8 full layers. Price each class at what it can actually retain.
        let slidingWindow = layerMix.slidingWindow ?? maxPositions
        let slidingPositions = min(maxPositions, max(1, slidingWindow))
        // Gemma's global attention can use different heads/dimensions from
        // sliding attention. Both K and V remain in the cache even when their
        // projections share weights (attention_k_eq_v).
        let fullAttentionDims: Int64
        if stringValue(config["model_type"]) == "mimo_v2",
            stringValue(config["attention_projection_layout"]) == "fused_qkv" {
            fullAttentionDims = Int64(kvHeads) * Int64(headDim + (intValue(config["v_head_dim"]) ?? headDim))
        } else if let globalHeadDim = intValue(config["global_head_dim"]), globalHeadDim > 0 {
            let globalHeads = intValue(config["num_global_key_value_heads"]) ?? kvHeads
            fullAttentionDims = 2 * Int64(max(1, globalHeads)) * Int64(globalHeadDim)
        } else {
            fullAttentionDims = perTokenCacheDims
        }
        let kvBytes =
            (Int64(layerMix.fullAttention) * Int64(maxPositions) * fullAttentionDims
                + Int64(layerMix.slidingAttention) * Int64(slidingPositions) * perTokenCacheDims)
            * Int64(dtypeBytes)

        // SSM companion state is much smaller than full KV but still real.
        // Count it from the same config so hybrid families have an explicit
        // budget instead of hiding under the percentage fallback.
        let mambaLayers = layerMix.linearState
        let mambaHeads = intValue(config["mamba_num_heads"]) ?? 0
        let ssmState = intValue(config["ssm_state_size"]) ?? intValue(config["mamba_d_state"]) ?? 0
        let convKernel = intValue(config["conv_kernel"]) ?? intValue(config["mamba_d_conv"]) ?? 0
        let mambaHeadDim = intValue(config["mamba_head_dim"]) ?? 0
        let mambaStatePerLayer =
            Int64(max(0, mambaHeads))
            * Int64(max(0, ssmState + convKernel * max(1, mambaHeadDim)))
        // GDN/GLA linear-attention layers (qwen3_5, Bailing KDA) keep a
        // per-head (keyDim x valueDim) matmul state instead of mamba-style
        // SSM state; their config speaks `linear_*`, not `mamba_*`.
        let modelType = stringValue(config["model_type"])?.lowercased() ?? ""
        let qwenHybrid = Self.isQwenHybridDecoder(modelType)
        // Qwen35Configuration supplies these defaults; Qwen3Next requires
        // the dimensions explicitly and rejects incomplete configurations.
        let qwen35Defaults = qwenHybrid && modelType != "qwen3_next"
        let linearVHeads = intValue(config["linear_num_value_heads"]) ?? (qwen35Defaults ? 64 : 0)
        let linearKeyDim = intValue(config["linear_key_head_dim"]) ?? (qwen35Defaults ? 192 : 0)
        let linearValueDim = intValue(config["linear_value_head_dim"]) ?? (qwen35Defaults ? 128 : 0)
        let linearStatePerLayer =
            Int64(max(0, linearVHeads))
            * Int64(max(0, linearKeyDim))
            * Int64(max(0, linearValueDim))
        var ssmBytes =
            Int64(max(0, mambaLayers))
            * max(mambaStatePerLayer, linearStatePerLayer)
            * Int64(dtypeBytes)

        var companionBytes: Int64 = 0
        if qwenHybrid {
            // GDN recurrence is float32 even when weights/KV are BF16. Its
            // convolution tail is stored in the activation dtype separately.
            let keyHeads = max(0, intValue(config["linear_num_key_heads"]) ?? (qwen35Defaults ? 16 : 0))
            let convRows = max(0, (intValue(config["linear_conv_kernel_dim"]) ?? 4) - 1)
            let convWidth = 2 * keyHeads * linearKeyDim + linearVHeads * linearValueDim
            ssmBytes = Int64(max(0, mambaLayers)) * (
                linearStatePerLayer * 4 + Int64(convRows) * Int64(max(0, convWidth)) * Int64(dtypeBytes)
            )
            if modelType == "qwen4_exp" || modelType == "qwen4_exp_text"
                || modelType == "qwen4_moe" || modelType == "qwen4_moe_text"
            {
                // QSA retains both raw index keys and derived pooled blocks.
                // The pooled lane is omitted from SSD serialization but exists
                // during execution; never price a child from disk size alone.
                let indexDim = max(1, intValue(config["indexer_head_dim"]) ?? 128)
                let ratio = max(1, intValue(config["indexer_compress_ratio"]) ?? 4)
                companionBytes = Int64(layerMix.fullAttention) * Int64(indexDim)
                    * Int64(maxPositions + maxPositions / ratio) * Int64(dtypeBytes)
                // PLE keeps normalized gated hyper-state, not its embedding.
                // Layer IDs are one-based; each layer owns one PLE regardless
                // of repeated IDs. Token history is int32, separate from the
                // activation-dtype dilated convolution tail.
                let pleIDs = (config["ple_layer_ids"] as? [Int]) ?? [2]
                let pleLayers = Set(pleIDs.filter { $0 > 0 && $0 <= hiddenLayers }).count
                let pleWidth = max(0, intValue(config["hidden_size"]) ?? 0)
                    * max(0, intValue(config["hc_count"]) ?? 4)
                let ngram = max(1, intValue(config["ngram_size"]) ?? 3)
                let pleRows = max(0, (intValue(config["ple_conv_kernel_size"]) ?? 4) - 1) * ngram
                companionBytes += Int64(pleLayers) * (
                    Int64(pleWidth) * Int64(pleRows) * Int64(dtypeBytes) + Int64(ngram - 1) * 4)
            }
        }

        // Leave room for masks, logits, transient activation slices, and
        // allocator slack without scaling by total routed-expert disk size.
        let floor: Int64 = 512 * 1024 * 1024
        let stateBytes = kvBytes + ssmBytes + companionBytes
        let slack = Int64(Double(stateBytes) * 0.25)
        return max(floor, stateBytes + slack)
    }

    /// Per-class layer counts for cache pricing. `declaredPerLayer` records
    /// whether the config carried an explicit per-layer topology (so the
    /// whole-model sliding-window clamp must not be applied on top of it).
    struct AttentionLayerMix {
        var fullAttention: Int = 0
        var slidingAttention: Int = 0
        var linearState: Int = 0
        var slidingWindow: Int? = nil
        var declaredPerLayer: Bool = false
    }

    private static func isQwenHybridDecoder(_ modelType: String) -> Bool {
        ["qwen3_5", "qwen3_5_text", "qwen3_5_moe", "qwen3_5_moe_text",
         "qwen3_next", "qwen4_exp", "qwen4_exp_text", "qwen4_moe", "qwen4_moe_text"].contains(modelType)
    }

    /// Resolve the decoder-shaped config for VLM wrappers that nest it under
    /// `text_config` (gemma4_unified, qwen3_5 VL packs). Nested keys win;
    /// top-level keys (model_type et al.) survive as fallback.
    static func resolvedDecoderConfig(_ config: [String: Any]) -> [String: Any] {
        guard intValue(config["num_hidden_layers"]) == nil,
            let text = config["text_config"] as? [String: Any],
            intValue(text["num_hidden_layers"]) != nil
        else { return config }
        return config.merging(text) { _, nested in nested }
    }

    static func attentionLayerMix(in config: [String: Any]) -> AttentionLayerMix {
        var mix = AttentionLayerMix()
        mix.slidingWindow =
            intValue(config["sliding_window"])
            ?? intValue(config["sliding_window_size"])
            ?? intValue(config["attention_chunk_size"])

        let modelType = stringValue(config["model_type"])?.lowercased() ?? ""

        if modelType == "mimo_v2", let pattern = config["hybrid_layer_pattern"] as? [Int] {
            // Full layers must never inherit the sliding-window clamp.
            mix.declaredPerLayer = true
            let layers = intValue(config["num_hidden_layers"]) ?? 0
            if pattern.count == layers, pattern.allSatisfy({ $0 == 0 || $0 == 1 }) {
                mix.fullAttention = pattern.filter { $0 == 0 }.count
                mix.slidingAttention = pattern.filter { $0 == 1 }.count
            } else {
                mix.fullAttention = layers
            }
            return mix
        }

        if let types = config["layer_types"] as? [Any] {
            // Gemma4 / qwen3_5-style explicit per-layer topology.
            mix.declaredPerLayer = true
            // The shared suffix reads earlier layers' KV; Gemma creates no
            // independent cache for those layers. Count only actual owners.
            let shared = max(0, intValue(config["num_kv_shared_layers"]) ?? 0)
            let owners =
                shared > 0 && shared < types.count
                ? Array(types.prefix(types.count - shared)) : types
            for raw in owners {
                switch stringValue(raw)?.lowercased() ?? "" {
                case "full_attention", "attention", "attn":
                    mix.fullAttention += 1
                case "sliding_attention", "chunked_attention":
                    mix.slidingAttention += 1
                case "linear_attention", "mamba", "ssm", "recurrent":
                    mix.linearState += 1
                default:
                    // Unknown type: price it as full attention rather than
                    // silently dropping it from the budget.
                    mix.fullAttention += 1
                }
            }
            return mix
        }

        if let blocks = config["layers_block_type"] as? [Any] {
            mix.declaredPerLayer = true
            for raw in blocks {
                switch stringValue(raw)?.lowercased() ?? "" {
                case "attention", "attn", "*":
                    mix.fullAttention += 1
                case "mamba", "linear_attention", "ssm":
                    mix.linearState += 1
                default:
                    break
                }
            }
            return mix
        }

        if let pattern = stringValue(config["hybrid_override_pattern"]), !pattern.isEmpty {
            mix.declaredPerLayer = true
            mix.fullAttention = pattern.filter { $0 == "*" || $0 == "A" || $0 == "a" }.count
            mix.linearState = pattern.filter { $0 == "M" || $0 == "m" }.count
            return mix
        }

        let hiddenLayers = intValue(config["num_hidden_layers"]) ?? 0

        // Qwen hybrid runtimes synthesize their layer list from the interval
        // when layer_types is absent. Count the same owners as newCache(),
        // including trailing recurrent layers. Do not apply this convention
        // to unrelated architectures that happen to use an interval field.
        if Self.isQwenHybridDecoder(modelType), hiddenLayers > 0 {
            let interval = intValue(config["full_attention_interval"]) ?? 4
            if interval > 0 {
                mix.declaredPerLayer = true
                mix.fullAttention = hiddenLayers / interval
                mix.linearState = hiddenLayers - mix.fullAttention
                return mix
            }
        }

        // Bailing hybrids (Ling 3.0 / Raptor) declare no per-layer list; the
        // rule lives in code: every `layer_group_size`-th layer is global
        // MLA attention, trailing partial-group layers are global too, and
        // everything else is KDA linear state. Counting all 24 layers as MHA
        // priced Raptor's KV 3.2x over what its 6 MLA layers can ever hold.
        if ["bailing_hybrid", "bailing_moe_v3", "bailing_moe_v3_vl"].contains(modelType),
            let groupSize = intValue(config["layer_group_size"]), groupSize > 1,
            hiddenLayers > 0
        {
            mix.fullAttention = hiddenLayers / groupSize + hiddenLayers % groupSize
            mix.linearState = hiddenLayers - mix.fullAttention
            return mix
        }

        var physicalLayers = hiddenLayers

        // Nanbeige 4.2 executes one physical attention stack repeatedly while
        // retaining independent KV state for every (loop, layer) pair. Its
        // runtime therefore creates `physicalLayers * totalLoops` cache slots,
        // not one slot per weight-bearing layer. Keep this architecture-scoped:
        // `num_loops` has unrelated meanings in other model configurations.
        if modelType == "nanbeige", physicalLayers > 0 {
            let loopLossWeights = config["loop_loss_weights"] as? [Any]
            let totalLoops =
                if let loopLossWeights, !loopLossWeights.isEmpty {
                    loopLossWeights.count + 1
                } else {
                    max(1, intValue(config["num_loops"]) ?? 1)
                }
            physicalLayers *= totalLoops
        }

        mix.fullAttention = physicalLayers
        return mix
    }

    private static func effectiveKVPositionBudget(config: [String: Any]) -> Int? {
        // Sliding-window/chunked attention families such as MiMo expose a very
        // large theoretical context window, but vMLX does not preallocate KV
        // for that full value at load time. The pre-load crash gate should
        // budget the configured active window instead of rejecting before the
        // mmap/JANGTQ path can prove its footprint.
        let window =
            intValue(config["sliding_window_size"])
            ?? intValue(config["sliding_window"])
            ?? intValue(config["attention_chunk_size"])
        guard let window, window > 0 else { return nil }
        if config["sliding_window_size"] != nil
            || config["sliding_window"] != nil
            || config["attention_chunk_size"] != nil
        {
            return window
        }
        return nil
    }

    private static func cacheElementByteWidth(config: [String: Any]) -> Int {
        let raw =
            stringValue(config["kv_cache_dtype"])
            ?? stringValue(config["mamba_ssm_cache_dtype"])
            ?? stringValue(config["torch_dtype"])
            ?? stringValue(config["dtype"])
            ?? "bfloat16"
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "float32", "fp32", "f32": return 4
        case "float8", "fp8", "e4m3", "e5m2": return 1
        default: return 2
        }
    }

    /// Public read of the last feasibility assessment for `/health` + UI.
    public func lastRAMFeasibilitySnapshot() -> RAMFeasibility? {
        lastRAMFeasibility
    }

    public func lastMemorySafetyLoadDecisionSnapshot() -> MemorySafetyLoadDecision? {
        lastMemorySafetyLoadDecision
    }

    static func estimatedMemorySafetyWorkingSetBytes(
        loadFootprintBytes: Int64,
        physicalMemoryBytes: UInt64,
        modelDirectory: URL? = nil
    ) -> UInt64? {
        guard physicalMemoryBytes > 0 else { return nil }
        if let modelDirectory,
            let payload = LocalVisionEvidence.residentMiMoPayloadBytes(modelDirectory),
            let architectureHeadroom = estimatedArchitectureKVHeadroomBytes(
                at: modelDirectory,
                kvRetentionCap: ServerRuntimeSettingsStore.resolvedKVRetentionCap()) {
            // Native packed gather matmul never materializes a BF16 expert bank.
            // Price actual payloads (including lazy media towers) plus the resolved
            // KV topology. The 2 GiB floor covers load/activation/allocator scratch;
            // resident text proof used ~1 GiB above its 96 GiB packed payload.
            // A percentage of all 256 experts invents ~25 GiB of temporary data.
            let scratch = UInt64(max(2 << 30, architectureHeadroom))
            let total = payload.addingReportingOverflow(scratch)
            return total.overflow ? nil : total.partialValue
        }
        return GPUMemoryBudget.estimatedChatWorkingSetBytes(
            onDiskBytes: loadFootprintBytes
        )
    }

    static func memorySafetyRequestEstimateMessage(
        estimatedWorkingSetBytes: UInt64?,
        resolvedLoadBudgetBytes: UInt64?,
        sandboxVMBytes: UInt64 = SandboxMemoryReservation.currentBytes
    ) -> String {
        let bytesPerGB = Double(1 << 30)
        let sandboxNote =
            sandboxVMBytes > 0
            ? String(
                format: " The running sandbox VM holds ~%.1f GB of that budget; lower Sandbox → Memory or stop the sandbox to free it.",
                Double(sandboxVMBytes) / bytesPerGB)
            : ""
        guard let estimatedWorkingSetBytes, let resolvedLoadBudgetBytes else {
            return "The request exceeds the selected Memory Safety load budget." + sandboxNote
        }
        let estimatedGB = Double(estimatedWorkingSetBytes) / bytesPerGB
        let budgetGB = Double(resolvedLoadBudgetBytes) / bytesPerGB
        return String(
            format:
                "Estimated request working set ~%.1f GB exceeds the selected ~%.1f GB load budget.",
            estimatedGB,
            budgetGB
        ) + sandboxNote
    }

    /// Shared verdict math for the pre-load advisory gate
    /// (`checkRAMFeasibility`) and the chat input's candidate-load projection
    /// (`projectedLoadFeasibility`), so the two assessments can't drift.
    ///
    /// On unified-memory Macs the OS satisfies a load by compressing,
    /// evicting, or paging, so the immediately-free page count
    /// (`available`) routinely sits below a model's full weight size even
    /// when the load would succeed. A hard threshold refusal here is a fake
    /// stability fix: it avoids crashes by blocking valid mmap-backed
    /// loads. Keep the signal, evict idle resident models before this
    /// point, and let real load errors propagate.
    /// Internal (not private) so unit tests can drive the boundary math with
    /// synthetic byte counts; production callers are the two methods above.
    static func buildRAMFeasibility(
        modelName: String,
        incomingWeightsBytes: Int64,
        incomingLoadFootprintBytes: Int64,
        resident: Int64,
        inflightOther: Int64,
        kvHeadroom: Int64,
        physical: Int64,
        available: Int64,
        automaticMemoryLimitsDisabled: Bool =
            ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled()
    ) -> RAMFeasibility {
        let requiredAvailable = incomingLoadFootprintBytes + kvHeadroom
        let projected = resident + inflightOther + incomingLoadFootprintBytes + kvHeadroom
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let softLimit = Int64(Double(physical) * thresholds.soft)
        let hardLimit = Int64(Double(physical) * thresholds.hard)

        // `available` is physical minus unreclaimable memory (wired,
        // compressor, non-purgeable anonymous). Anonymous pages of idle
        // processes still compress on demand and load-time transients spike,
        // so a strict `required > available` comparison flags loads that
        // succeed without pressure on any busy machine. Allow a slack of 10%
        // of physical before calling free pages short.
        let reclaimSlack = physical / 10
        let lowAvailable = available > 0 && requiredAvailable > available + reclaimSlack
        let verdict: RAMFeasibility.Verdict
        if projected > hardLimit || projected > softLimit || lowAvailable {
            verdict = .tight
        } else {
            verdict = .ok
        }

        return RAMFeasibility(
            modelName: modelName,
            verdict: verdict,
            incomingWeightsBytes: incomingWeightsBytes,
            incomingLoadFootprintBytes: incomingLoadFootprintBytes,
            residentWeightsBytes: resident,
            kvHeadroomBytes: kvHeadroom,
            projectedBytes: projected,
            physicalMemoryBytes: physical,
            availableMemoryBytes: available,
            requiredAvailableBytes: requiredAvailable,
            softLimitBytes: softLimit,
            hardLimitBytes: hardLimit,
            automaticMemoryLimitsDisabled: automaticMemoryLimitsDisabled,
            gpuBudgetBytes: Self.gpuBudgetBytes(physicalMemoryBytes: physical),
            timestamp: Date()
        )
    }

    /// The Metal working set available to a machine with `physicalMemoryBytes`
    /// of unified memory. Weights that don't fit here get paged rather than
    /// rejected, which reads as a catastrophically slow model rather than a
    /// failed load — see `GPUMemoryBudget`.
    static func gpuBudgetBytes(physicalMemoryBytes physical: Int64) -> Int64 {
        let bytesPerGB: Double = 1024 * 1024 * 1024
        let budgetGB = GPUMemoryBudget.budgetGB(
            physicalMemoryGB: Double(physical) / bytesPerGB
        )
        return Int64(budgetGB * bytesPerGB)
    }

    /// Capacity needed without compressing anonymous pages belonging to other
    /// processes. File-backed reclaim is already included in `available`; it
    /// must not be credited again as a percentage of physical memory.
    static func materializedLoadRequiredAvailableBytes(
        loadFootprintBytes: Int64,
        kvHeadroomBytes: Int64,
        estimatedWorkingSetBytes: UInt64?,
        inflightOtherBytes: Int64,
        physicalBytes: Int64
    ) -> Int64? {
        guard loadFootprintBytes > 0, kvHeadroomBytes >= 0,
            inflightOtherBytes >= 0, physicalBytes > 0,
            let estimate = estimatedWorkingSetBytes, estimate <= UInt64(Int64.max)
        else { return nil }
        let (weightsAndKV, overflow1) = loadFootprintBytes.addingReportingOverflow(kvHeadroomBytes)
        guard !overflow1 else { return nil }
        let (working, overflow2) = max(weightsAndKV, Int64(estimate))
            .addingReportingOverflow(inflightOtherBytes)
        guard !overflow2 else { return nil }
        // Share the existing handoff admission headroom, rather than inventing
        // a second hidden percentage limit for ordinary model loads.
        let reserve = ChatResidencyHandoff.headroomBytes
        let (required, overflow3) = working.addingReportingOverflow(reserve)
        return overflow3 ? nil : required
    }

    static func materializedLoadFits(requiredBytes: Int64?, availableBytes: Int64) -> Bool {
        guard let requiredBytes, requiredBytes > 0, availableBytes > 0 else { return false }
        return requiredBytes <= availableBytes
    }

    /// Pre-load RAM feasibility assessment. Records `lastRAMFeasibility` for
    /// observability but does not reject a user-requested load solely because
    /// RAM is currently full or projected pressure crosses a configured
    /// fraction of physical memory. Unified-memory macOS can compress, purge,
    /// and page mmap-backed weights; hard rejection here blocked valid
    /// JANG/JANGTQ/quantized loads before vMLX could prove the real footprint.
    /// Applies to all eviction policies.
    private func checkRAMFeasibility(
        modelName: String,
        incomingWeightsBytes: Int64,
        incomingLoadFootprintBytes: Int64,
        excludingResident excludedName: String?,
        modelDirectory: URL? = nil,
        refuseOnShortfall: Bool = false,
        automaticMemoryLimitsDisabled: Bool =
            ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled()
    ) throws {
        let physical = Int64(ProcessInfo.processInfo.physicalMemory)
        guard physical > 0, incomingWeightsBytes > 0 else { return }

        let resident = residentWeightBytes(excluding: excludedName)
        // Other cold loads already past the gate but not yet resident. Without
        // this, two concurrent loads of different models each see only the
        // (empty) cache and both pass, doubling the real footprint.
        let inflightOther = inflightLoadWeightBytes(excluding: excludedName)
        let kvHeadroom = Self.estimatedKVHeadroomBytes(
            forWeights: incomingLoadFootprintBytes,
            modelDirectory: modelDirectory,
            modelName: modelName
        )
        let assessment = Self.buildRAMFeasibility(
            modelName: modelName,
            incomingWeightsBytes: incomingWeightsBytes,
            incomingLoadFootprintBytes: incomingLoadFootprintBytes,
            resident: resident,
            inflightOther: inflightOther,
            kvHeadroom: kvHeadroom,
            physical: physical,
            available: Self.availableMemoryBytes(),
            automaticMemoryLimitsDisabled: automaticMemoryLimitsDisabled
        )

        lastRAMFeasibility = assessment

        // Report the materialized-load estimate without treating a transient
        // host-capacity sample as a hard admission limit. Explicit runtime
        // memory limits and Strict-mode validation remain separate gates.
        if refuseOnShortfall {
            let required = Self.materializedLoadRequiredAvailableBytes(
                loadFootprintBytes: incomingLoadFootprintBytes,
                kvHeadroomBytes: kvHeadroom,
                estimatedWorkingSetBytes: Self.estimatedMemorySafetyWorkingSetBytes(
                    loadFootprintBytes: incomingLoadFootprintBytes,
                    physicalMemoryBytes: UInt64(physical), modelDirectory: modelDirectory),
                inflightOtherBytes: inflightOther,
                physicalBytes: physical)
            let available = assessment.availableMemoryBytes
            if !Self.materializedLoadFits(requiredBytes: required, availableBytes: available) {
                let requiredDescription = required.map { "~\($0 >> 30) GiB" } ?? "an unavailable working-set estimate"
                let message = "Not enough reclaimable memory to load \(modelName): resident weights, KV, working state and host reserve require \(requiredDescription), but only ~\(max(0, available) >> 30) GiB is available. Close other apps or unload other models, then retry."
                // This is a heuristic capacity warning, not proof that an
                // allocation will fail or that every mapped page must be
                // resident. Keep the warning visible in load diagnostics.
                genLog.warning(
                    "loadContainer: memory estimate tight for \(modelName, privacy: .public): required=\(requiredDescription, privacy: .public) available=\(available, privacy: .public) — loading anyway (\(message, privacy: .public))"
                )
            }
        }

        switch assessment.verdict {
        case .ok:
            break
        case .tight:
            genLog.warning(
                "loadContainer: RAM tight for \(modelName, privacy: .public) projected=\(assessment.projectedBytes, privacy: .public) soft=\(assessment.softLimitBytes, privacy: .public) hard=\(assessment.hardLimitBytes, privacy: .public) physical=\(physical, privacy: .public) available=\(assessment.availableMemoryBytes, privacy: .public) requiredAvailable=\(assessment.requiredAvailableBytes, privacy: .public)"
            )
        case .refused:
            genLog.warning(
                "loadContainer: RAM assessment marked refused for \(modelName, privacy: .public), but RAM pressure preflight is advisory; proceeding"
            )
            CrashReportingService.recordBreadcrumb(
                category: "model.load",
                message: "ram-advisory model=\(modelName) verdict=refused"
            )
        }
    }

    /// True when no fresh cold load would happen for `canonicalName`, so the
    /// tight-fit projection must not run: the model is already resident or a
    /// load for it is in flight. Static and sequence-driven so unit tests can
    /// exercise the alias/casing boundary without a real model load.
    static func isProjectionSuppressed(
        canonicalName: String,
        residentNames: some Sequence<String>,
        inflightNames: some Sequence<String>
    ) -> Bool {
        residentNames.contains { $0.caseInsensitiveCompare(canonicalName) == .orderedSame }
            || inflightNames.contains { $0.caseInsensitiveCompare(canonicalName) == .orderedSame }
    }

    /// Projected RAM feasibility for loading `name`, computed WITHOUT loading
    /// anything. Backs the chat input's tight-fit disclaimer and send gate.
    ///
    /// Returns `nil` when no new load would happen or nothing can be
    /// projected: the model is already resident, isn't installed locally, or
    /// its bundle size can't be determined. Never mutates
    /// `lastRAMFeasibility` and never gates the runtime load path — the
    /// returned snapshot is a UI-layer signal keyed to the documented
    /// soft/hard RAM threshold settings.
    public func projectedLoadFeasibility(for name: String) async -> RAMFeasibility? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !isResidentInRuntime(trimmed) else { return nil }
        guard let found = ModelManager.findInstalledModel(named: trimmed) else { return nil }
        // The runtime caches residents under the canonical installed-bundle
        // name (lowercased repo, e.g. `qwen3-8b-4bit`), while the chat picker
        // passes the full catalog id (`mlx-community/Qwen3-8B-4bit`). Checking
        // only the raw string treated an already-resident model as a fresh
        // cold load — its own footprint had shrunk `available`, so the banner
        // warned that loading it "again" would be tight and never cleared.
        // An in-flight load is likewise a decision already made; projecting
        // "will it fit" against memory the load itself is consuming
        // double-counts it, and the post-load re-check settles the banner.
        guard
            !Self.isProjectionSuppressed(
                canonicalName: found.name,
                residentNames: allResidentModelNames,
                inflightNames: Set(inflightLoadWeights.keys)
                    .union(trexLoadingModels)
                    .union(trexLoadingTasks.keys)
            )
        else { return nil }
        guard let localURL = Self.findLocalDirectory(forModelId: found.id) else { return nil }

        let physical = Int64(ProcessInfo.processInfo.physicalMemory)
        guard physical > 0 else { return nil }
        let weightsBytes = candidateWeightsSizeBytes(modelName: found.name, directory: localURL)
        let loadFootprintBytes = Int64(
            clamping: Self.engineAwareResidentWeightBytes(
                modelId: found.id,
                modelName: found.name,
                directory: localURL,
                rawWeightsBytes: weightsBytes
            )
        )
        let effectiveWeightsBytes = weightsBytes > 0 ? weightsBytes : loadFootprintBytes
        guard effectiveWeightsBytes > 0, loadFootprintBytes > 0 else { return nil }
        let kvHeadroom = Self.estimatedKVHeadroomBytes(
            forWeights: loadFootprintBytes,
            modelDirectory: localURL,
            modelName: found.name
        )

        // Strict single-model evicts the current resident before the load
        // starts, so the projection must not double-count it. Flexible
        // (multi-model) residency keeps other models around. Exclusions use
        // the canonical name — the key the runtime actually caches under.
        let policy =
            await ServerConfigurationStore.load()?.modelEvictionPolicy ?? .strictSingleModel
        let resident = policy == .strictSingleModel ? 0 : residentWeightBytes(excluding: found.name)
        let inflightOther = inflightLoadWeightBytes(excluding: found.name)

        return Self.buildRAMFeasibility(
            modelName: trimmed,
            incomingWeightsBytes: effectiveWeightsBytes,
            incomingLoadFootprintBytes: loadFootprintBytes,
            resident: resident,
            inflightOther: inflightOther,
            kvHeadroom: kvHeadroom,
            physical: physical,
            available: Self.availableMemoryBytes()
        )
    }

    /// Resolve the live, authoritative memory facts used to admit one
    /// same-local-model subagent batch.
    ///
    /// This deliberately shares the normal model-load policy instead of
    /// teaching `SpawnBatchTool` another weight/JANG/materialization formula:
    /// the target footprint follows the same preliminary Memory Safety plan as
    /// `loadContainer`, while per-child cache/state comes from the existing
    /// architecture-aware KV/SSM/activation estimator. Resident parent bytes
    /// are counted as releasable only when the already-resolved handoff plan
    /// will actually unload them.
    private struct SubagentMemoryProfile {
        let canonicalName: String
        let summaries: [ModelCacheSummary]
        let targetAlreadyResident: Bool
        let targetLoadFootprintBytes: Int64?
        let perActiveChildHeadroomBytes: Int64?
        let requestBoundedChildHeadroomBytes: Int64?
        let resolvedLoadBudgetBytes: UInt64?
        let memorySafetyAllowsLoad: Bool
    }

    private func subagentMemoryProfile(
        for modelName: String,
        requestEstimate: SubagentChildRequestEstimate? = nil
    ) async -> SubagentMemoryProfile? {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let found = ModelManager.findInstalledModel(named: trimmed),
            let localURL = Self.findLocalDirectory(forModelId: found.id)
        else {
            return nil
        }

        let canonicalName = found.name
        let summaries = await cachedModelSummaries()
        let targetAlreadyResident = summaries.contains { summary in
            let residentName =
                ModelManager.findInstalledModel(named: summary.name)?.name
                ?? summary.name
            return residentName.caseInsensitiveCompare(canonicalName) == .orderedSame
        }
        let settings = ServerRuntimeSettingsStore.snapshot()
        let resolvedEngine = LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .text,
            modelId: found.id,
            modelName: canonicalName
        )
        let rawWeightsBytes = candidateWeightsSizeBytes(
            modelName: canonicalName,
            directory: localURL
        )
        let engineResidentBytes = Self.engineAwareResidentWeightBytes(
            modelId: found.id,
            modelName: canonicalName,
            directory: localURL,
            rawWeightsBytes: rawWeightsBytes,
            engine: resolvedEngine
        )
        let targetLoadFootprintBytes: Int64? =
            engineResidentBytes > 0 ? Int64(clamping: engineResidentBytes) : nil
        let perActiveChildHeadroomBytes = targetLoadFootprintBytes.map {
            Self.estimatedKVHeadroomBytes(
                forWeights: $0,
                modelDirectory: localURL,
                modelName: canonicalName,
                kvRetentionCap: nil
            )
        }
        // Price the exact ceiling forwarded to child execution. The runtime
        // rejects tokenized prompts plus output allowance above that ceiling.
        // defaultMaxKVSize is a conditional policy, not a guaranteed bound.
        let requestBoundedChildHeadroomBytes: Int64? = {
            guard let estimate = requestEstimate,
                let footprint = targetLoadFootprintBytes,
                let boundedPositions = estimate.boundedPositionBudget()
            else { return nil }
            return Self.estimatedKVHeadroomBytes(
                forWeights: footprint,
                modelDirectory: localURL,
                modelName: canonicalName,
                kvRetentionCap: nil,
                requestPositionLimit: boundedPositions
            )
        }()
        let estimatedWorkingSetBytes: UInt64?
        let admissionPlan: VMLXResolvedMemorySafetyPlan
        if resolvedEngine == .trex {
            estimatedWorkingSetBytes = targetLoadFootprintBytes.flatMap {
                Self.estimatedTrexWorkingSetBytes(
                    residentWeightBytes: UInt64(max(0, $0)),
                    physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
                )
            }
            admissionPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
                for: settings,
                baseLoadConfiguration: .osaurusProduction,
                bundleFacts: nil,
                host: MemoryStatus.snapshot(),
                request: VMLXMemoryRequestEstimate(workingSetBytes: estimatedWorkingSetBytes)
            )
        } else {
            estimatedWorkingSetBytes = targetLoadFootprintBytes.flatMap {
                Self.estimatedMemorySafetyWorkingSetBytes(
                    loadFootprintBytes: $0,
                    physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                    modelDirectory: localURL
                )
            }
            admissionPlan = Self.resolveMemorySafetyLoadPlan(
                modelName: canonicalName,
                modelDirectory: localURL,
                settings: settings,
                baseLoadConfiguration: .osaurusProduction,
                inspectBundleFacts: true,
                request: VMLXMemoryRequestEstimate(
                    workingSetBytes: estimatedWorkingSetBytes
                )
            )
        }
        return SubagentMemoryProfile(
            canonicalName: canonicalName,
            summaries: summaries,
            targetAlreadyResident: targetAlreadyResident,
            targetLoadFootprintBytes: targetLoadFootprintBytes,
            perActiveChildHeadroomBytes: perActiveChildHeadroomBytes,
            requestBoundedChildHeadroomBytes: requestBoundedChildHeadroomBytes,
            resolvedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
            memorySafetyAllowsLoad: admissionPlan.blockingIssues.isEmpty
        )
    }

    func subagentBatchMemoryFacts(
        for modelName: String,
        residencyPlan: ResidencyPlan,
        requestEstimate: SubagentChildRequestEstimate? = nil
    ) async -> SubagentBatchMemoryFacts? {
        await SubagentBatchAdmissionPlanner.memoryFactsAfterReclaimingIfNeeded(
            ramSafetyEnabled: residencyPlan.ramSafetyEnabled,
            sample: {
                await self.sampleSubagentBatchMemoryFacts(
                    for: modelName,
                    residencyPlan: residencyPlan,
                    requestEstimate: requestEstimate
                )
            },
            reclaim: { await self.reclaimMemoryForSubagentAdmission() }
        )
    }

    /// Price a memory-fitted history window from the SAME recovered sample.
    /// The caller must install the returned ceiling on the child contract
    /// before using these facts for admission. Unknown and critically
    /// pressured models retain the existing refusal policy; a cold model is
    /// fitted with its weights and the full cold-load reserve charged.
    func affordableSubagentContext(
        for modelName: String,
        requested: Int,
        minimum: Int,
        memory: SubagentBatchMemoryFacts
    ) -> (positions: Int, facts: SubagentBatchMemoryFacts)? {
        guard let found = ModelManager.findInstalledModel(named: modelName),
            let directory = Self.findLocalDirectory(forModelId: found.id),
            let footprint = memory.targetLoadFootprintBytes,
            footprint > 0, footprint <= UInt64(Int64.max),
            found.name.caseInsensitiveCompare(memory.canonicalModelKey) == .orderedSame
        else { return nil }
        func price(_ positions: Int) -> UInt64? {
            Self.nonnegativeUInt64(Self.estimatedKVHeadroomBytes(
                forWeights: Int64(footprint),
                modelDirectory: directory,
                modelName: found.name,
                kvRetentionCap: nil,
                requestPositionLimit: positions
            ))
        }
        guard let positions = SubagentBatchAdmissionPlanner.affordablePositionCeiling(
            requested: requested, minimum: minimum, memory: memory,
            headroomForPositions: price
        ), let bytes = price(positions) else { return nil }
        return (positions, memory.pricingChildHeadroom(bytes))
    }

    private func sampleSubagentBatchMemoryFacts(
        for modelName: String,
        residencyPlan: ResidencyPlan,
        requestEstimate: SubagentChildRequestEstimate?
    ) async -> SubagentBatchMemoryFacts? {
        guard
            let profile = await subagentMemoryProfile(
                for: modelName,
                requestEstimate: requestEstimate
            )
        else {
            return nil
        }
        // Handoff planning runs after the exact parent is released. Its freed
        // bytes are already reflected in the host sample; disk sizes and
        // unrelated residents must never become hypothetical credit.

        let allocatorAllowance: UInt64? = modelCache[profile.canonicalName].flatMap { holder in
            Self.nonnegativeUInt64(Int64(max(
                Memory.cacheLimit,
                generationAllocatorCacheLimit(
                            holder: holder,
                            requestStrategy: (try? holder.nativeMTPAdmission.requestStrategy(
                                loaded: holder.draftStrategy,
                                mtp: ServerRuntimeSettingsStore.snapshot().mtp
                            ))
                        )
            )))
        }

        return SubagentBatchMemoryFacts(
            canonicalModelKey: profile.canonicalName,
            targetAlreadyResident: profile.targetAlreadyResident,
            targetLoadFootprintBytes: profile.targetLoadFootprintBytes.flatMap(
                Self.nonnegativeUInt64
            ),
            perActiveChildHeadroomBytes: profile.perActiveChildHeadroomBytes.flatMap(
                Self.nonnegativeUInt64
            ),
            requestBoundedChildHeadroomBytes: profile.requestBoundedChildHeadroomBytes
                .flatMap(Self.nonnegativeUInt64),
            // Normal loading and handoff use this same host estimator. After
            // allocator recovery the planner waits out the kernel's cached
            // statistics window before sampling again. Never credit freed
            // buffers arithmetically: other work may have consumed the RAM.
            reclaimableBytes: ChatResidencyHandoff.sampledAvailableMemoryBytes()
                .flatMap(Self.nonnegativeUInt64),
            releasableParentBytes: 0,
            resolvedLoadBudgetBytes: profile.resolvedLoadBudgetBytes,
            osHeadroomBytes: Self.nonnegativeUInt64(ChatResidencyHandoff.headroomBytes) ?? 0,
            memoryPressure: SubagentMemoryPressure.sampled(),
            allocatorCacheAllowanceBytes: allocatorAllowance
        )
    }

    private nonisolated static func nonnegativeUInt64(_ value: Int64) -> UInt64? {
        guard value >= 0 else { return nil }
        return UInt64(value)
    }

    /// Memoized bundle-size lookup for `projectedLoadFeasibility`: the UI
    /// re-polls every ~2s while a banner is up, and `computeWeightsSizeBytes`
    /// re-reads directory metadata / index JSON on every call. Keyed by model
    /// name and invalidated when the resolved directory changes.
    private var candidateWeightsBytesCache: [String: (path: String, bytes: Int64)] = [:]

    private func candidateWeightsSizeBytes(modelName: String, directory: URL) -> Int64 {
        if let cached = candidateWeightsBytesCache[modelName], cached.path == directory.path {
            return cached.bytes
        }
        let bytes = Self.computeWeightsSizeBytes(at: directory, modelName: modelName)
        if bytes > 0 {
            candidateWeightsBytesCache[modelName] = (directory.path, bytes)
        }
        return bytes
    }

    private static func availableMemoryBytes() -> Int64 {
        // One host-memory definition for normal loads, residency handoffs,
        // and subagent admission. Do not duplicate vm_statistics arithmetic:
        // the old handoff copy drifted and falsely refused sequential children
        // after ACTIVE mmap/file-cache pages grew during child 1.
        ChatResidencyHandoff.availableMemoryBytes()
    }

    private func residentWeightBytes(excluding excludedName: String? = nil) -> Int64 {
        let vmlxBytes = modelCache.reduce(Int64(0)) { total, entry in
            if entry.key == excludedName { return total }
            return total + entry.value.weightsSizeBytes
        }
        let trexBytes = trexResidentWeights.reduce(Int64(0)) { total, entry in
            if entry.key == excludedName || modelCache[entry.key] != nil { return total }
            return total + entry.value
        }
        return vmlxBytes + trexBytes
    }

    /// Weight bytes reserved by loads in flight (past the pre-load gate, not
    /// yet resident). Counted by `checkRAMFeasibility` so a concurrent cold
    /// load of a *different* model is visible to the gate.
    private func inflightLoadWeightBytes(excluding excludedName: String? = nil) -> Int64 {
        inflightLoadWeights.reduce(Int64(0)) { total, entry in
            if entry.key == excludedName { return total }
            return total + entry.value
        }
    }

    /// Acquire the process-wide cold-load slot, or throw `CancellationError`
    /// if the caller is cancelled while queued. The wait itself is unbounded
    /// on purpose — a queued load must not barge into MLX/Metal setup while
    /// another cold load holds the slot — but it is always escapable: the
    /// caller's cancellation (Stop, turn deadline) releases the waiter
    /// immediately instead of leaving it parked behind a wedged native load.
    private func acquireColdLoadSlot() async throws {
        if !coldLoadActive {
            coldLoadActive = true
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                coldLoadWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelColdLoadWaiter(id: waiterID) }
        }
    }

    /// Remove and fail one queued waiter. No-op when the waiter was already
    /// resumed (slot handed over) or removed — a continuation is resumed at
    /// most once because both paths remove it from the queue first.
    private func cancelColdLoadWaiter(id: UUID) {
        guard let index = coldLoadWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = coldLoadWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseColdLoadSlot() {
        guard coldLoadActive else { return }
        if !coldLoadWaiters.isEmpty {
            let next = coldLoadWaiters.removeFirst()
            next.continuation.resume(returning: ())
        } else {
            coldLoadActive = false
        }
    }

    /// Refuse a `.background` load that is about to disturb someone else's model.
    ///
    /// This is deliberately **synchronous**. `ModelRuntime` is an actor, so an
    /// actor-isolated segment with no `await` in it runs to completion without
    /// interleaving. Callers must therefore observe the conflict (read
    /// `loadingTasks` / `modelCache`) and call this in the *same* segment — no
    /// suspension in between. That is what makes the refusal atomic with the
    /// eviction it is preventing.
    ///
    /// Checking-then-awaiting from outside the actor (the old
    /// `hasLoadInFlight()` + `preload()` shape) cannot work: whatever the probe
    /// saw is already stale by the time the load runs.
    private func refuseBackgroundLoadIfItWouldDisturb(
        intent: ModelLoadIntent,
        requested: String,
        conflict: @autoclosure () -> ResidencyRefusedError.Conflict
    ) throws {
        guard intent == .background else { return }
        let refusal = ResidencyRefusedError(requestedModel: requested, conflict: conflict())
        genLog.info(
            "loadContainer: refusing background load model=\(requested, privacy: .public) reason=\(refusal.errorDescription ?? "", privacy: .public)"
        )
        throw refusal
    }

    /// Await a different model load without cancelling it, then publish the
    /// resulting holder into the live cache when it completed successfully.
    /// Used by flexible residency and handoff restoration; both must preserve
    /// an already-started materialization rather than destroy another
    /// request's load.
    private func awaitConflictingLoadWithoutCancellation(
        name: String,
        record: LoadingTaskRecord
    ) async {
        do {
            let holder = try await record.task.value
            _ = try? await finishLoadedContainer(
                name: name,
                holder: holder,
                loadID: record.id
            )
        } catch {
            if loadingTasks[name]?.id == record.id {
                loadingTasks.removeValue(forKey: name)
            }
            supersededLoadingTaskIDs.remove(record.id)
        }
    }

    /// Resolve a different model load observed in the current actor segment.
    ///
    /// The same decision is required before and after acquiring the cold-load
    /// slot. Keeping it here prevents those two residency loops from drifting:
    /// strict interactive loads cancel and drain, strict handoff restoration
    /// waits, background work refuses atomically, and flexible residency waits.
    private func resolveConflictingLoad(
        requestedName: String,
        otherName: String,
        otherRecord: LoadingTaskRecord,
        policy: ModelEvictionPolicy,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken?,
        afterColdLoadWait: Bool
    ) async throws {
        let suffix = afterColdLoadWait ? " after cold-load wait" : ""
        if policy == .strictSingleModel, intent != .handoffRestore {
            try refuseBackgroundLoadIfItWouldDisturb(
                intent: intent,
                requested: requestedName,
                conflict: .wouldCancelLoadInFlight(otherName)
            )
            genLog.info(
                "loadContainer: strict drain of in-flight load \(otherName, privacy: .public)\(suffix, privacy: .public)"
            )
            await cancelAndDrainLoadingTasks([(otherName, otherRecord)])
            return
        }

        if policy == .strictSingleModel {
            guard let restoreOwnershipToken,
                otherRecord.childOwnershipToken == restoreOwnershipToken
            else {
                throw HandoffRestoreBlockedError(
                    requestedModel: requestedName,
                    protectedResident: otherName
                )
            }
            genLog.info(
                "loadContainer: handoff restore waiting for in-flight load \(otherName, privacy: .public)\(suffix, privacy: .public)"
            )
        }
        await awaitConflictingLoadWithoutCancellation(
            name: otherName,
            record: otherRecord
        )
    }

    private func cancelAndDrainTrexLoadingTask(
        name: String,
        record: TrexLoadingTaskRecord,
        quit: Bool = false
    ) async {
        record.task.cancel()
        if let trex = LocalRuntimeBackends.trexText {
            if quit {
                await trex.cancelAllForProcessExit()
            } else {
                await trex.cancel(modelName: name)
            }
        }
        if !quit {
            _ = try? await record.task.value
        }
        if trexLoadingTasks[name]?.id == record.id {
            trexLoadingTasks.removeValue(forKey: name)
        }
        trexLoadingModels.remove(name)
    }

    /// Unified cross-engine conflict resolution for an in-flight TREX load,
    /// mirroring `resolveConflictingLoad` for vMLX.
    private func resolveConflictingTrexLoad(
        requestedName: String,
        otherName: String,
        otherRecord: TrexLoadingTaskRecord,
        policy: ModelEvictionPolicy,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken?,
        afterColdLoadWait: Bool
    ) async throws {
        let suffix = afterColdLoadWait ? " after cold-load wait" : ""
        if policy == .strictSingleModel, intent != .handoffRestore {
            try refuseBackgroundLoadIfItWouldDisturb(
                intent: intent,
                requested: requestedName,
                conflict: .wouldCancelLoadInFlight(otherName)
            )
            genLog.info(
                "loadContainer: strict drain of in-flight TREX load \(otherName, privacy: .public)\(suffix, privacy: .public)"
            )
            await cancelAndDrainTrexLoadingTask(name: otherName, record: otherRecord)
            return
        }

        if policy == .strictSingleModel {
            guard let restoreOwnershipToken,
                otherRecord.childOwnershipToken == restoreOwnershipToken
            else {
                throw HandoffRestoreBlockedError(
                    requestedModel: requestedName,
                    protectedResident: otherName
                )
            }
            genLog.info(
                "loadContainer: handoff restore waiting for in-flight TREX load \(otherName, privacy: .public)\(suffix, privacy: .public)"
            )
        }
        _ = try? await otherRecord.task.value
        if trexLoadingTasks[otherName]?.id == otherRecord.id {
            trexLoadingTasks.removeValue(forKey: otherName)
        }
        trexLoadingModels.remove(otherName)
    }

    /// Unified strict-single-model resident eviction across BOTH vMLX and TREX,
    /// applying identical `.handoffRestore` (`HandoffRestoreBlockedError`) and
    /// `.background` refusal guards to either engine's residents.
    private func evictOtherResidentForStrictSingleModel(
        requestedName: String,
        otherName: String,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken?
    ) async throws {
        if intent == .handoffRestore {
            guard let restoreOwnershipToken,
                residentMetadata[otherName]?.childOwnershipToken == restoreOwnershipToken
            else {
                throw HandoffRestoreBlockedError(
                    requestedModel: requestedName,
                    protectedResident: otherName
                )
            }
            let result = await unloadChildOwned(
                name: otherName,
                by: restoreOwnershipToken
            )
            guard result == .unloaded || result == .notResident else {
                throw HandoffRestoreBlockedError(
                    requestedModel: requestedName,
                    protectedResident: otherName
                )
            }
        } else {
            try refuseBackgroundLoadIfItWouldDisturb(
                intent: intent,
                requested: requestedName,
                conflict: .wouldEvictResident(otherName)
            )
            try await strictEvict(otherName)
        }
    }

    /// True while any model load is registered or holds the cold-load slot.
    ///
    /// Diagnostics only. Do **not** gate a load on this: the answer is stale the
    /// moment it returns, because the load you would then start runs on a later
    /// actor hop. Pass `intent: .background` down into the load instead and let
    /// `refuseBackgroundLoadIfItWouldDisturb` decide atomically.
    func hasLoadInFlight() -> Bool {
        !loadingTasks.isEmpty || !trexLoadingTasks.isEmpty || !trexLoadingModels.isEmpty || coldLoadActive
    }

    /// True when some model other than `name` is resident. Speculative
    /// warm-ups consult this: loading a non-resident model under the strict
    /// single-model policy evicts whoever is resident, so a launch-time
    /// warm-up for a restored UI selection must not fire over a model an API
    /// client is actively using. Matches both the full picker id and its
    /// unprefixed tail against the canonical cache keys.
    func hasResidentModelOther(than name: String) -> Bool {
        let tail = name.split(separator: "/").last.map(String.init) ?? name
        return allResidentModelNames.contains {
            $0.caseInsensitiveCompare(name) != .orderedSame
                && $0.caseInsensitiveCompare(tail) != .orderedSame
        }
    }

    /// Flexible mode can keep multiple small models resident, but it must not
    /// keep a huge model while starting another huge load. Mirror the
    /// configured RAM soft threshold before entering `loadWeights` so
    /// Hy3-sized residents do not collide with the next load.
    private func unloadForFlexibleResidentBudget(
        targetName: String,
        incomingWeightsSizeBytes: Int64,
        intent: ModelLoadIntent = .interactive,
        restoreOwnershipToken: ModelResidencyOwnershipToken? = nil
    ) async throws {
        let limit = Self.flexibleResidentBudgetBytes()
        guard limit > 0 else { return }

        var skippedUnunloadable = Set<String>()
        while residentWeightBytes(excluding: targetName) + incomingWeightsSizeBytes > limit {
            var candidates: [(key: String, bytes: Int64)] = []
            for (name, holder) in modelCache where name != targetName && !skippedUnunloadable.contains(name) {
                candidates.append((name, holder.weightsSizeBytes))
            }
            for name in trexResidentModels where name != targetName && modelCache[name] == nil && !skippedUnunloadable.contains(name) {
                candidates.append((name, trexResidentWeights[name] ?? 0))
            }
            guard let candidate = candidates.max(by: { $0.bytes < $1.bytes }) else {
                return
            }

            // Flexible mode evicts too, just for a different reason (RAM budget
            // rather than strict single-model). Without this the "background
            // never disturbs a resident model" contract would hold only under
            // the default policy — a silent hole for anyone on manualMultiModel.
            try refuseBackgroundLoadIfItWouldDisturb(
                intent: intent,
                requested: targetName,
                conflict: .wouldEvictResident(candidate.key)
            )
            if intent == .handoffRestore {
                guard let restoreOwnershipToken,
                    residentMetadata[candidate.key]?.childOwnershipToken
                        == restoreOwnershipToken
                else {
                    throw HandoffRestoreBlockedError(
                        requestedModel: targetName,
                        protectedResident: candidate.key
                    )
                }
            }
            if parentRetentions.holds(residentMetadata[candidate.key]?.identity) {
                skippedUnunloadable.insert(candidate.key)
                continue
            }
            genLog.info(
                "loadContainer: flexible budget eviction of \(candidate.key, privacy: .public) before loading \(targetName, privacy: .public) residentBytes=\(self.residentWeightBytes(excluding: targetName), privacy: .public) incomingBytes=\(incomingWeightsSizeBytes, privacy: .public) limitBytes=\(limit, privacy: .public)"
            )
            guard await unload(name: candidate.key, reason: .modelSwitch)
                || residencyIdentity(named: candidate.key) == nil
            else {
                throw ParentResidencyRetentionError.unloadDidNotComplete(candidate.key)
            }
        }
    }

    /// The preparation permit spans a possible head upgrade AND acquiring the stream lease.
    /// This prevents a second request from evicting a holder another request is about to use.
    /// Existing streams drain naturally; cancellation never cancels another agent's work.
    private func prepareContainer(
        id: String,
        name: String,
        intent: ModelLoadIntent = .interactive,
        restoreOwnershipToken: ModelResidencyOwnershipToken? = nil,
        alignmentRepairActivity: UUID? = nil,
        alignmentRepairSession: String? = nil,
        mtp: VMLXServerMTPSettings? = nil,
        keepCacheInRAM: Bool? = nil,
        pinForGeneration: Bool = false
    ) async throws -> SessionHolder {
        let gate = preparationGates[name] ?? MLXBatchAdapter.SoloGenerationGate()
        preparationGates[name] = gate
        guard let permit = await gate.acquire(modelName: name) else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            if let mtp, let previous = modelCache[name]?.preparedMTP,
                AgentSpeculationPolicy.requiresPreparation(
                    previous: previous, next: mtp, hasLoadedStrategy: modelCache[name]?.draftStrategy != nil)
            {
                try await ModelLease.shared.waitForZeroCancellable(name)
                try Task.checkCancellation()
                var requestSettings = ServerRuntimeSettingsStore.snapshot()
                requestSettings.mtp = mtp
                // A per-agent Off -> On selection reaches this path without a global
                // settings notification. Resolve its real load facts before evicting
                // the target, just as applySpeculativeLoadChange does for Server edits.
                let kept = modelCache[name].map {
                    keepResidentForSpeculativeChange($0, settings: requestSettings)
                } ?? false
                if !kept {
                    try await strictEvict(name)
                }
            }
            let desiredCache = Self.effectiveCacheSettings(
                inheriting: ServerRuntimeSettingsStore.snapshot(),
                keepCacheInRAM: keepCacheInRAM
            ).cache
            let allowCacheReconfigure = Self.shouldReconfigureResidentCache(
                intent: intent,
                keepCacheInRAM: keepCacheInRAM
            )
            if allowCacheReconfigure,
                let existing = modelCache[name],
                existing.cacheSettings?.pagedKV.enabled != desiredCache.pagedKV.enabled
                    || existing.cacheSettings?.prefix.enabled != desiredCache.prefix.enabled
                    || existing.cacheSettings?.liveKVCodec != desiredCache.liveKVCodec
                    || existing.cacheSettings?.turboQuantKeyBits != desiredCache.turboQuantKeyBits
                    || existing.cacheSettings?.turboQuantValueBits != desiredCache.turboQuantValueBits
            {
                try await ModelLease.shared.waitForZeroCancellable(name)
                try Task.checkCancellation()
                if let resident = modelCache[name],
                    resident.cacheSettings?.pagedKV.enabled != desiredCache.pagedKV.enabled
                        || resident.cacheSettings?.prefix.enabled != desiredCache.prefix.enabled
                        || resident.cacheSettings?.liveKVCodec != desiredCache.liveKVCodec
                        || resident.cacheSettings?.turboQuantKeyBits != desiredCache.turboQuantKeyBits
                        || resident.cacheSettings?.turboQuantValueBits != desiredCache.turboQuantValueBits
                {
                    let wasRAMEnabled = resident.cacheSettings?.pagedKV.enabled == true
                    // Tear down the cached BatchEngine so the next request binds to the
                    // freshly installed CacheCoordinator instead of a stale engine reference.
                    await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)
                    await Self.installCacheCoordinator(on: resident, keepCacheInRAM: keepCacheInRAM)
                    if wasRAMEnabled && !desiredCache.pagedKV.enabled {
                        await MetalGate.shared.enterModelTeardown(model: name)
                        Stream.gpu.synchronize()
                        Memory.clearCache()
                        await MetalGate.shared.exitModelTeardown(model: name)
                    }
                }
            }
            while true {
                let holder = try await loadContainer(
                    id: id, name: name, intent: intent,
                    restoreOwnershipToken: restoreOwnershipToken,
                    alignmentRepairActivity: alignmentRepairActivity,
                    alignmentRepairSession: alignmentRepairSession, mtp: mtp,
                    keepCacheInRAM: keepCacheInRAM)
                // A cancelled warmup can already have published this holder. Return it
                // leased so generation's post-load cancellation cleanup can unload it;
                // throwing here would orphan the resident graph before that cleanup.
                if pinForGeneration {
                    await ModelLease.shared.acquire(name)
                    // GC/global settings can suspend this actor too. Never return an evicted graph.
                    guard modelCache[name] === holder else {
                        await ModelLease.shared.release(name)
                        continue
                    }
                }
                await permit.release()
                return holder
            }
        } catch {
            await permit.release()
            throw error
        }
    }

    private func loadContainer(
        id: String,
        name: String,
        intent: ModelLoadIntent = .interactive,
        restoreOwnershipToken: ModelResidencyOwnershipToken? = nil,
        alignmentRepairActivity: UUID? = nil,
        alignmentRepairSession: String? = nil,
        mtp: VMLXServerMTPSettings? = nil,
        keepCacheInRAM: Bool? = nil
    ) async throws -> SessionHolder {
        try Task.checkCancellation()
        let parentRetention = ParentResidencyRetentionContext.current
        // Admission applies to warm reuse too, before eviction or MLX allocation.
        if let directory = Self.findLocalDirectory(forModelId: id) {
            try ModelManifest.validateLoad(at: directory)
        }
        let policy = await ServerConfigurationStore.load()?.modelEvictionPolicy ?? .strictSingleModel
        let loadStartedAt = CFAbsoluteTimeGetCurrent()
        genLog.info(
            "loadContainer: begin model=\(name, privacy: .public) id=\(id, privacy: .public) policy=\(policy.rawValue, privacy: .public)"
        )
        // Timeline breadcrumb so a main-thread hang that surfaces with an unsymbolicated
        // native stack still shows whether a model load was in flight. Model id only, no PII.
        CrashReportingService.recordBreadcrumb(category: "model.load", message: "begin model=\(name)")

        while true {
            try Task.checkCancellation()
            try validateParentRetention(parentRetention, target: name)
            if let existing = modelCache[name] {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - loadStartedAt) * 1000)
                genLog.info(
                    "loadContainer: cache hit model=\(name, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
                )
                return existing
            }

            if let existingRecord = loadingTasks[name] {
                do {
                    let holder = try await existingRecord.task.value
                    let published = try await finishLoadedContainer(
                        name: name,
                        holder: holder,
                        loadID: existingRecord.id
                    )
                    // A coalesced load validates its original owner, not this
                    // waiter. Explicit parent unload may revoke our permit
                    // while the foreign load (or its warm-up) is awaited.
                    try validateParentRetention(parentRetention, target: name)
                    return published
                } catch is CancellationError {
                    if loadingTasks[name]?.id == existingRecord.id {
                        loadingTasks.removeValue(forKey: name)
                    }
                    supersededLoadingTaskIDs.remove(existingRecord.id)
                    continue
                } catch {
                    if loadingTasks[name]?.id == existingRecord.id {
                        loadingTasks.removeValue(forKey: name)
                    }
                    supersededLoadingTaskIDs.remove(existingRecord.id)
                    throw error
                }
            }

            if let otherLoading = loadingTasks.first(where: { $0.key != name }) {
                if parentRetention != nil {
                    throw ResidencyRefusedError(
                        requestedModel: name,
                        conflict: .wouldCancelLoadInFlight(otherLoading.key)
                    )
                }
                try await resolveConflictingLoad(
                    requestedName: name,
                    otherName: otherLoading.key,
                    otherRecord: otherLoading.value,
                    policy: policy,
                    intent: intent,
                    restoreOwnershipToken: restoreOwnershipToken,
                    afterColdLoadWait: false
                )
                continue
            }

            if let otherTrexLoading = trexLoadingTasks.first(where: { $0.key != name }) {
                if parentRetention != nil {
                    throw ResidencyRefusedError(
                        requestedModel: name,
                        conflict: .wouldCancelLoadInFlight(otherTrexLoading.key)
                    )
                }
                try await resolveConflictingTrexLoad(
                    requestedName: name,
                    otherName: otherTrexLoading.key,
                    otherRecord: otherTrexLoading.value,
                    policy: policy,
                    intent: intent,
                    restoreOwnershipToken: restoreOwnershipToken,
                    afterColdLoadWait: false
                )
                continue
            }

            if policy == .strictSingleModel, parentRetention == nil,
                let other = modelCache.keys.first(where: { $0 != name })
            {
                if intent == .handoffRestore {
                    guard let restoreOwnershipToken,
                        residentMetadata[other]?.childOwnershipToken
                            == restoreOwnershipToken
                    else {
                        throw HandoffRestoreBlockedError(
                            requestedModel: name,
                            protectedResident: other
                        )
                    }
                    let result = await unloadChildOwned(
                        name: other,
                        by: restoreOwnershipToken
                    )
                    guard result == .unloaded || result == .notResident else {
                        throw HandoffRestoreBlockedError(
                            requestedModel: name,
                            protectedResident: other
                        )
                    }
                } else {
                    try refuseBackgroundLoadIfItWouldDisturb(
                        intent: intent,
                        requested: name,
                        conflict: .wouldEvictResident(other)
                    )
                    try await strictEvict(other)
                }
                continue
            }

            if parentRetention == nil && policy == .strictSingleModel {
                let otherTrex: String?
                if let cached = trexResidentModels.first(where: { $0 != name }) {
                    otherTrex = cached
                } else if let trex = LocalRuntimeBackends.trexText {
                    otherTrex = await trex.residentModelNames().first(where: { $0 != name })
                } else {
                    otherTrex = nil
                }
                if let otherTrex {
                    try await evictOtherResidentForStrictSingleModel(
                        requestedName: name,
                        otherName: otherTrex,
                        intent: intent,
                        restoreOwnershipToken: restoreOwnershipToken
                    )
                    continue
                }
            }

            break
        }

        try await acquireColdLoadSlot()
        defer { releaseColdLoadSlot() }

        while true {
            try Task.checkCancellation()
            try validateParentRetention(parentRetention, target: name)
            if let existing = modelCache[name] {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - loadStartedAt) * 1000)
                genLog.info(
                    "loadContainer: cache hit after cold-load wait model=\(name, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
                )
                return existing
            }

            if let existingRecord = loadingTasks[name] {
                do {
                    let holder = try await existingRecord.task.value
                    let published = try await finishLoadedContainer(
                        name: name,
                        holder: holder,
                        loadID: existingRecord.id
                    )
                    try validateParentRetention(parentRetention, target: name)
                    return published
                } catch is CancellationError {
                    if loadingTasks[name]?.id == existingRecord.id {
                        loadingTasks.removeValue(forKey: name)
                    }
                    supersededLoadingTaskIDs.remove(existingRecord.id)
                    continue
                } catch {
                    if loadingTasks[name]?.id == existingRecord.id {
                        loadingTasks.removeValue(forKey: name)
                    }
                    supersededLoadingTaskIDs.remove(existingRecord.id)
                    throw error
                }
            }

            if let otherLoading = loadingTasks.first(where: { $0.key != name }) {
                if parentRetention != nil {
                    throw ResidencyRefusedError(
                        requestedModel: name,
                        conflict: .wouldCancelLoadInFlight(otherLoading.key)
                    )
                }
                // Re-checked after `acquireColdLoadSlot()`, which suspends —
                // the actor is reentrant across it, so the pre-slot check above
                // proves nothing about the state we see now.
                try await resolveConflictingLoad(
                    requestedName: name,
                    otherName: otherLoading.key,
                    otherRecord: otherLoading.value,
                    policy: policy,
                    intent: intent,
                    restoreOwnershipToken: restoreOwnershipToken,
                    afterColdLoadWait: true
                )
                continue
            }

            if let otherTrexLoading = trexLoadingTasks.first(where: { $0.key != name }) {
                if parentRetention != nil {
                    throw ResidencyRefusedError(
                        requestedModel: name,
                        conflict: .wouldCancelLoadInFlight(otherTrexLoading.key)
                    )
                }
                try await resolveConflictingTrexLoad(
                    requestedName: name,
                    otherName: otherTrexLoading.key,
                    otherRecord: otherTrexLoading.value,
                    policy: policy,
                    intent: intent,
                    restoreOwnershipToken: restoreOwnershipToken,
                    afterColdLoadWait: true
                )
                continue
            }

            if policy == .strictSingleModel, parentRetention == nil,
                let other = modelCache.keys.first(where: { $0 != name })
            {
                if intent == .handoffRestore {
                    guard let restoreOwnershipToken,
                        residentMetadata[other]?.childOwnershipToken
                            == restoreOwnershipToken
                    else {
                        throw HandoffRestoreBlockedError(
                            requestedModel: name,
                            protectedResident: other
                        )
                    }
                    let result = await unloadChildOwned(
                        name: other,
                        by: restoreOwnershipToken
                    )
                    guard result == .unloaded || result == .notResident else {
                        throw HandoffRestoreBlockedError(
                            requestedModel: name,
                            protectedResident: other
                        )
                    }
                } else {
                    try refuseBackgroundLoadIfItWouldDisturb(
                        intent: intent,
                        requested: name,
                        conflict: .wouldEvictResident(other)
                    )
                    try await strictEvict(other)
                }
                continue
            }

            if parentRetention == nil && policy == .strictSingleModel {
                let otherTrex: String?
                if let cached = trexResidentModels.first(where: { $0 != name }) {
                    otherTrex = cached
                } else if let trex = LocalRuntimeBackends.trexText {
                    otherTrex = await trex.residentModelNames().first(where: { $0 != name })
                } else {
                    otherTrex = nil
                }
                if let otherTrex {
                    try await evictOtherResidentForStrictSingleModel(
                        requestedName: name,
                        otherName: otherTrex,
                        intent: intent,
                        restoreOwnershipToken: restoreOwnershipToken
                    )
                    continue
                }
            }

            break
        }

        try Task.checkCancellation()
        // Genuinely cold from here (cache hits and in-flight waits returned
        // above): swap growth during this episode is what the swap-pressure
        // banner reports as coinciding with the load. Warm reuse never
        // resets the baseline; a second cold load extends the same episode.
        SwapPressureMonitor.shared.beginResidencyEpisode(model: name)
        guard let localURL = Self.findLocalDirectory(forModelId: id) else {
            throw NSError(
                domain: "ModelRuntime",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Model not downloaded: \(name)"]
            )
        }
        genLog.info(
            "loadContainer: local directory model=\(name, privacy: .public) path=\(localURL.path, privacy: .public)"
        )

        // Older local copies do not receive corrected Hub sidecars. Migrate
        // only the exact Ornith 1.5 35B-A3B Qwen3.5-MoE bundle before vMLX
        // inspects MTP policy; every other MTP family remains untouched.
        do {
            if try LocalGenerationDefaults.repairOrnith15A3BManualMTPBlockIfNeeded(
                at: localURL,
                modelName: name
            ) {
                genLog.warning(
                    "stamped Ornith 1.5 35B MTP safety metadata model=\(name, privacy: .public) manualBlocked=true"
                )
            }
        } catch {
            genLog.error(
                "failed to stamp Ornith 1.5 35B MTP safety metadata model=\(name, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            throw NSError(
                domain: "ModelRuntime",
                code: 422,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Ornith 1.5 35B requires a local MTP safety update, but Osaurus could not update its bundle metadata. \(error.localizedDescription)"
                ]
            )
        }
        let loadBundleFacts = LoadBundleFacts.inspect(bundleURL: localURL)

        // One-time, idempotent bundle-metadata repair for the Laguna XS 2.1
        // release that shipped an incorrect/missing top_k in some artifacts.
        // This happens before both compatibility inspection and
        // `loadModelContainer`, so Osaurus and vMLX read the same corrected
        // files. It is intentionally not an in-memory/global sampler override:
        // explicit request top_k retains precedence after this migration.
        do {
            let repairedFiles =
                try LocalGenerationDefaults.repairLagunaXS21TopKIfNeeded(
                    at: localURL,
                    modelName: name
                )
            if !repairedFiles.isEmpty {
                genLog.info(
                    "repaired Laguna XS 2.1 sampling metadata model=\(name, privacy: .public) files=\(repairedFiles.joined(separator: ","), privacy: .public) topK=20"
                )
            }
        } catch {
            genLog.error(
                "failed to repair Laguna XS 2.1 sampling metadata model=\(name, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            throw NSError(
                domain: "ModelRuntime",
                code: 422,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Laguna XS 2.1 requires top_k 20, but Osaurus could not update its generation metadata. \(error.localizedDescription)"
                ]
            )
        }

        let installedModel =
            ModelManager.findInstalledMLXModel(named: id)
            ?? ModelManager.findInstalledMLXModel(named: name)
        let compatibilityReport = ModelCompatibilityDiagnostics.report(
            modelId: id,
            modelName: name,
            modelTypeHint: installedModel?.modelType,
            bundleURL: localURL,
            externalSource: installedModel?.externalSource
        )
        try ModelCompatibilityDiagnostics.validateLoadAllowed(
            compatibilityReport,
            modelName: name
        )
        genLog.info(
            "loadContainer: compatibility preflight model=\(name, privacy: .public) status=\(compatibilityReport.preflight.status.rawValue, privacy: .public) reason=\(compatibilityReport.preflight.reason.rawValue, privacy: .public)"
        )

        let probe = MLXModel(id: id, name: name, description: "", downloadURL: "")
        // `.automatic`: a load may fill in absent metadata, but it must not
        // rebuild a bundle the user deliberately trimmed or edited. Missing
        // weights are caught loudly by `verifyShardManifest` below and fixed
        // by the Repair button, not silently re-downloaded behind the user.
        let completeVerified = await ModelDownloadService.ensureComplete(
            for: probe,
            directory: localURL,
            intent: .automatic
        )
        if !completeVerified {
            // `ensureComplete` returns false when the remote file list couldn't
            // be fetched (offline / HF down) or a missing-file fetch failed. A
            // complete local bundle is still loadable offline, so this is a
            // warning, not a hard failure — the shard-manifest verification
            // below is the authoritative local-integrity gate.
            genLog.warning(
                "loadContainer: ensureComplete could not verify remote completeness model=\(name, privacy: .public) — proceeding on local files; will manifest-verify shards"
            )
        }
        try Task.checkCancellation()

        // Recheck after asynchronous preparation in case the bundle changed.
        // Automatic top-up never stamps a revision onto unverified weights.
        try ModelManifest.validateLoad(at: localURL)

        // Manifest-verify ALL weight shards. `MLXModel.isDownloaded` only
        // requires *one* `*.safetensors` file, so a partially-downloaded
        // sharded bundle (one shard present, the rest missing) passes the UI
        // gate but makes vmlx abort() the whole process on the first forward
        // pass when it can't find a referenced tensor. Fail loud here with a
        // clear error and keep the server up.
        try Self.verifyShardManifest(at: localURL, name: name)
        try Task.checkCancellation()

        // Preflight: JANGTQ/TurboQuant variants need a `jangtq_runtime.safetensors`
        // sidecar (signs + codebook arrays for the Metal kernels). vmlx's
        // LLMModelFactory dispatches to the JANGTQ class strictly on
        // `jang_config.json.weight_format == "mxtq"`, but the runtime cache is
        // only populated when the sidecar file exists. If the config asks for
        // JANGTQ and the sidecar is missing, vmlx reaches the first forward
        // pass, hits a precondition in TurboQuantSwitchLinear, and abort()s
        // the whole process — taking osaurus with it. Caught here so the user
        // gets a clear error and the server stays up.
        try await Self.ensureJANGTQSidecar(at: localURL, modelId: id, name: name)
        // Preflight: DeepSeek-V4.1 bundles with `engram_layer_ids` require
        // `engram_aux.safetensors` and the `engram/` weight shards. Catch a
        // partial download here with a clear, actionable message (and auto-
        // fetch the small 518 KB aux file if only it is missing) instead of
        // letting vmlx fail with an opaque EngramError.
        try await Self.ensureEngramAssets(at: localURL, modelId: id, name: name)
        // Read-only: report a Gemma-4 audio bundle that lacks the
        // `quantization.multimodal` stamp. This preflight no longer rewrites
        // config.json (osaurus#2633); see the function.
        Self.noteGemma4AudioBundleMissingMultimodalStamp(at: localURL, name: name)
        // Compute the incoming bundle's on-disk weight size for *every* policy.
        // Previously only `manualMultiModel` did this (strict left it 0), which
        // meant the resident-RAM accounting — and the pre-load feasibility gate
        // below — were blind under the default strict policy. The value also
        // feeds `mlxCacheLimit()` and the `/health` + model-picker surfaces.
        let weightsBytes = Self.computeWeightsSizeBytes(at: localURL, modelName: name)
        // A near-RAM-scale pack loads materialized (vmlx disables mmap so
        // its pages stay resident instead of refaulting from SSD every
        // decode step). Its real footprint is the full weight size — the
        // mmap hot-subset heuristic below under-counted Hy3-JANG_2K's 94 GB
        // as 28 GB — and the feasibility verdict becomes authoritative:
        // materialization allocates anonymous pages faster than macOS
        // reclaims file cache, so proceeding into a shortfall dies as a
        // Metal command-buffer abort mid-load, not graceful pressure
        // (observed live: available 101 GB loaded clean, 89 GB crashed).
        var preloadServerSettings = ServerRuntimeSettingsStore.snapshot()
        if let mtp { preloadServerSettings.mtp = mtp }
        let automaticMemoryLimitsDisabled =
            ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(
                for: preloadServerSettings
            )
        let preliminaryMemorySafetyPlan = Self.resolveMemorySafetyLoadPlan(
            modelName: name,
            modelDirectory: localURL,
            settings: preloadServerSettings,
            baseLoadConfiguration: .osaurusProduction,
            inspectBundleFacts: true
        )
        let willMaterialize =
            !preliminaryMemorySafetyPlan.loadConfiguration.useMmapSafetensors
        let loadFootprintBytes = Self.effectiveLoadFootprintBytes(
            rawWeightsBytes: weightsBytes,
            modelDirectory: localURL,
            modelName: name
        )
        genLog.info(
            "loadContainer: pre-load checks done model=\(name, privacy: .public) weightsBytes=\(weightsBytes, privacy: .public) loadFootprintBytes=\(loadFootprintBytes, privacy: .public) materialized=\(willMaterialize, privacy: .public)"
        )

        let estimatedWorkingSetBytes = Self.estimatedMemorySafetyWorkingSetBytes(
            loadFootprintBytes: loadFootprintBytes,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            modelDirectory: localURL
        )
        let admissionPlan = Self.resolveMemorySafetyLoadPlan(
            modelName: name,
            modelDirectory: localURL,
            settings: preloadServerSettings,
            baseLoadConfiguration: .osaurusProduction,
            inspectBundleFacts: true,
            request: VMLXMemoryRequestEstimate(
                workingSetBytes: estimatedWorkingSetBytes
            )
        )
        let blockingIssueMessages = admissionPlan.blockingIssues.map { issue in
            if issue.field == "memorySafety.requestEstimate" {
                return
                    "\(issue.field): \(Self.memorySafetyRequestEstimateMessage(estimatedWorkingSetBytes: estimatedWorkingSetBytes, resolvedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes))"
            }
            return "\(issue.field): \(issue.message)"
        }
        lastMemorySafetyLoadDecision = MemorySafetyLoadDecision(
            modelName: name,
            estimatedWorkingSetBytes: estimatedWorkingSetBytes,
            resolvedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
            allowed: blockingIssueMessages.isEmpty,
            displaySummary: admissionPlan.displaySummary,
            useMmapSafetensors: admissionPlan.loadConfiguration.useMmapSafetensors,
            blockingIssues: blockingIssueMessages,
            timestamp: Date()
        )
        if !blockingIssueMessages.isEmpty {
            let issueSummary = blockingIssueMessages.joined(separator: "; ")
            genLog.error(
                "loadContainer: memory safety refused \(name, privacy: .public): \(issueSummary, privacy: .public)"
            )
            throw MemorySafetyLoadRefusal(
                modelName: name,
                estimatedWorkingSetBytes: estimatedWorkingSetBytes,
                loadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
                issues: blockingIssueMessages
            )
        }

        // Reserve this load's footprint the instant it's known, BEFORE the
        // feasibility gate and the task registration below, so a concurrent
        // cold load of a different model that is also past the coordination
        // loop sees it. Cleared on every exit path (refuse, cancel, success)
        // — by the time the success path returns, the model is already
        // resident in `modelCache`, so dropping the reservation can't
        // momentarily under-count.
        inflightLoadWeights[name] = loadFootprintBytes
        defer { inflightLoadWeights.removeValue(forKey: name) }
        let inFlightMarker = InFlightRunMarker.shared.begin(
            .load, model: name, sessionId: ChatExecutionContext.currentSessionId,
            footprintBytes: estimatedWorkingSetBytes ?? UInt64(max(0, loadFootprintBytes)))
        defer { InFlightRunMarker.shared.end(inFlightMarker) }

        try Task.checkCancellation()

        if policy == .manualMultiModel {
            try await unloadForFlexibleResidentBudget(
                targetName: name,
                incomingWeightsSizeBytes: loadFootprintBytes,
                intent: parentRetention == nil ? intent : .background,
                restoreOwnershipToken: restoreOwnershipToken
            )
        }
        try Task.checkCancellation()

        // Pre-load RAM feasibility assessment (all policies). After strict
        // eviction / flexible budget trimming above, `resident` reflects what
        // will still be alive when this load lands. Pressure is reported via
        // health/logs; for mmap loads RAM fullness is not a user-requested
        // load block, but a materialized load short on free memory is
        // refused outright — see `willMaterialize` above.
        try checkRAMFeasibility(
            modelName: name,
            incomingWeightsBytes: weightsBytes,
            incomingLoadFootprintBytes: loadFootprintBytes,
            excludingResident: name,
            modelDirectory: localURL,
            refuseOnShortfall: willMaterialize && !automaticMemoryLimitsDisabled,
            automaticMemoryLimitsDisabled: automaticMemoryLimitsDisabled
        )

        // Tool-call format + reasoning parser are stamped automatically by
        // vmlx-swift's LLM/VLM factories from `jang_config.json` capabilities
        // and `config.json.model_type`. Server Runtime Settings may layer an
        // explicit parser override on top; the resulting ModelConfiguration
        // still enters through vmlx's factory registry, so BatchEngine remains
        // the single owner of parser execution and `.toolCall` emission.

        let loadID = allocateLoadingTaskID()
        try validateParentRetention(parentRetention, target: name)
        let task = Task<SessionHolder, Error> {
            if let activity = alignmentRepairActivity {
                await AlignmentPreparationState.shared.begin(
                    id: activity,
                    modelID: id,
                    sessionID: alignmentRepairSession
                )
            }
            defer {
                if let activity = alignmentRepairActivity {
                    DispatchQueue.main.async { AlignmentPreparationState.shared.finish(id: activity) }
                }
            }
            let taskStartedAt = CFAbsoluteTimeGetCurrent()
            genLog.info(
                "loadContainer: task start model=\(name, privacy: .public) loadID=\(loadID, privacy: .public)"
            )
            try Task.checkCancellation()
            let tokenizerLoader = SwiftTransformersTokenizerLoader()
            let serverSettings: VMLXServerRuntimeSettings = {
                var settings = ServerRuntimeSettingsStore.snapshot()
                if let mtp { settings.mtp = mtp }
                return settings
            }()
            Self.applyPerformancePolicy(serverSettings)
            let mtpPlan = try Self.resolveNativeMTPLaunchPlan(
                modelName: name,
                modelDirectory: localURL,
                settings: serverSettings
            )
            genLog.info(
                "loadContainer: resolved load plan model=\(name, privacy: .public) nativeMTP=\(mtpPlan.loadConfiguration.nativeMTP, privacy: .public) dsv4ActivationQAT=\(mtpPlan.loadConfiguration.deepseekV4ActivationQAT ?? false, privacy: .public) draftStrategy=\(Self.describeDraftStrategy(mtpPlan.draftStrategy), privacy: .public) reason=\(mtpPlan.reason, privacy: .public) status=\(mtpPlan.statusLine ?? "none", privacy: .public) memorySafety=\(mtpPlan.memorySafetySummary, privacy: .public)"
            )
            // Weight dequantization + kernel compilation drive the Metal
            // command queue. Hold the GPU gate as an exclusive producer so a
            // load can't run concurrently with an in-flight generation (or
            // another load / the embedder) on the shared device — that race
            // aborts the command buffer mid-flight. Released the moment the
            // heavy load returns; the metadata checks below are GPU-free.
            await MetalGate.shared.enterModelLoad(model: name)
            let container: ModelContainer
            do {
                var loadConfiguration = mtpPlan.loadConfiguration
                loadConfiguration.alignmentRepairAuthorization =
                    alignmentRepairActivity == nil
                    ? .disabled : .directUserSend
                let observer: @Sendable (AlignmentRepairProgress) -> Void = { progress in
                    guard let activity = alignmentRepairActivity else { return }
                    // FIFO delivery preserves copy/verify/install order; the
                    // matching finish is enqueued on this same queue.
                    DispatchQueue.main.async {
                        AlignmentPreparationState.shared.update(id: activity, progress: progress)
                    }
                }
                container = try await AlignmentRepairProgress.$observer.withValue(observer) {
                    try await loadModelContainer(
                        from: localURL,
                        using: tokenizerLoader,
                        configuration: serverSettings.resolvedModelConfiguration(
                            base: ModelConfiguration(directory: localURL)
                        ),
                        loadConfiguration: loadConfiguration
                    )
                }
            } catch {
                // Drain the load's GPU tail before releasing the exclusive gate
                // even on failure (a partially-evaluated dequant still left work
                // queued). See the success-path note below.
                Stream.gpu.synchronize()
                await MetalGate.shared.exitModelLoad(model: name)
                throw error
            }
            // Drain the GPU before releasing the exclusive model-load gate.
            // `loadModelContainer` dequantizes weights + compiles kernels via MLX
            // eval, which SUBMITS Metal work that can still be in async flight when
            // the call returns. Releasing the gate here while that tail is live lets
            // the next exclusive producer (another model load, or an image job)
            // start and race the in-flight command buffer — SIGSEGV in
            // `AGXG17XFamilyCommandBuffer tryCoalescingPreviousComputeCommandEncoder`
            // (observed under sustained chained gen→edit model churn). Symmetric
            // with the unload drain and the BatchEngine (#82) / ImageGenerationService
            // (#89) stream-finish drains: "gate released" must mean "GPU idle".
            Stream.gpu.synchronize()
            await MetalGate.shared.exitModelLoad(model: name)
            if Task.isCancelled {
                container.disableCaching()
                throw CancellationError()
            }
            let isVLM = await container.isVLM
            let constructedVision = await container.perform { context in
                (context.model as? ModalityBearing)?.modalities.contains(.vision) ?? context.isVLM
            }
            if LocalVisionEvidence.inspect(localURL).hasVision && !constructedVision {
                container.disableCaching()
                throw NSError(
                    domain: "OsaurusModelMedia",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "The installed bundle has vision configuration and weights, but its loaded runtime has no vision tower. The model was not admitted as text-only. Check the bundle's processor configuration and model-load diagnostics."
                    ]
                )
            }
            if Task.isCancelled {
                container.disableCaching()
                throw CancellationError()
            }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - taskStartedAt) * 1000)
            genLog.info(
                "loadContainer: task loaded model=\(name, privacy: .public) loadID=\(loadID, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) isVLM=\(isVLM, privacy: .public)"
            )
            let loadedNativeHead = await container.perform { context in
                (context.model as? any NativeMTPModel)?.nativeMTPAvailable ?? false
            }
            PrefillDebugLog.shared.log(
                "==LOAD SPECULATION model=\(name) strategy=\(Self.describeDraftStrategy(mtpPlan.draftStrategy)) "
                    + "nativeHeadRequested=\(mtpPlan.loadConfiguration.nativeMTP) nativeHeadLoaded=\(loadedNativeHead)"
            )
            // Best-effort diagnostic receipt; a disconnected stderr must not fail the load.
            RuntimeDiagnostics.write(Data(
                "[ModelRuntime] model_loaded model=\(name) elapsedMs=\(elapsedMs)\n".utf8))
            let holder = SessionHolder(
                name: name,
                container: container,
                generationDefaults: LocalGenerationDefaults.load(fromDirectory: localURL),
                weightsSizeBytes: loadFootprintBytes,
                weightsFingerprint: Self.weightsFingerprint(for: localURL),
                isVLM: isVLM,
                draftStrategy: mtpPlan.draftStrategy,
                dflash2BlockSize: mtpPlan.dflash2BlockSize,
                nativeMTPStatus: mtpPlan.statusLine,
                nativeMTPReason: mtpPlan.reason,
                nativeMTPAdmission: mtpPlan.admission,
                preparedMTP: serverSettings.mtp,
                // Profile allocator defaults must not replace the dynamic pool.
                // The total admitted budget also bounds its remaining capacity.
                // Routing the resolved plan value here folded the profile
                // default (128 MiB for Safe Auto / Strict) into every load,
                // which collapses deep-context decode under memory pressure
                // (see `explicitAllocatorCacheLimitBytes`).
                allocatorCacheLimitBytes: Self.explicitAllocatorCacheLimitBytes(
                    customAllocatorCacheBytes:
                        serverSettings.memorySafety.customAllocatorCacheBytes
                ),
                admittedWorkingSetBytes: estimatedWorkingSetBytes,
                admittedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
                // Store the load-time DSV4 fact. Native MTP is resolved per
                // request so toggling MTP Off cannot keep using the enlarged
                // request allocator window. DeepSeek-V4.1 affine JANG needs the
                // same window: a 2048-token prefill chunk's scratch exceeds the
                // persistent pool, so buffers were freed and re-created inside
                // every chunk (reference serving: 4 GB pool 475 pp/s, 16 GB 769).
                requiresAdmittedMLXAllocatorCeiling:
                    loadBundleFacts.isPlainDeepseekV4AffineJANG
                    || loadBundleFacts.isDeepseekV41AffineJANG,
                modelVolumeKind: HandledGPUFailureReport.volumeKind(of: localURL),
                speculativeLoadFacts: SpeculativeLoadFacts(
                    loadConfiguration: mtpPlan.loadConfiguration, draftStrategy: mtpPlan.draftStrategy),
                modelDirectory: localURL
            )

            // Install the cache coordinator before the coalesced load task
            // returns its holder. `finishLoadedContainer` publishes the holder
            // in `modelCache` and is actor-reentrant across its post-load MTP
            // warm-up; installing there let a rapid UI send observe a loaded
            // model whose BatchEngine still had no coordinator. The request
            // then generated coherently but could neither fetch nor store its
            // SSD prefix. Keeping this inside the single shared load task makes
            // "load complete" mean the configured prefix/paged/L2 policy is
            // already attached for every waiter.
            await Self.installCacheCoordinator(on: holder, keepCacheInRAM: keepCacheInRAM)
            return holder
        }

        loadingTasks[name] = LoadingTaskRecord(
            id: loadID,
            task: task,
            childOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken,
            parentRetention: parentRetention
        )

        do {
            let holder = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task {
                    await ModelRuntime.shared.cancelLoadingTask(name: name, loadID: loadID)
                }
            }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - loadStartedAt) * 1000)
            genLog.info(
                "loadContainer: task value returned model=\(name, privacy: .public) loadID=\(loadID, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
            )
            CrashReportingService.recordBreadcrumb(
                category: "model.load",
                message: "loaded model=\(name) elapsedMs=\(elapsedMs)"
            )
            let published = try await finishLoadedContainer(
                name: name,
                holder: holder,
                loadID: loadID
            )
            try validateParentRetention(parentRetention, target: name)
            return published
        } catch {
            if loadingTasks[name]?.id == loadID {
                loadingTasks.removeValue(forKey: name)
            }
            supersededLoadingTaskIDs.remove(loadID)
            // A failed/cancelled cold load must not leave a stale swap
            // baseline behind (unless another model remains resident, whose
            // episode continues).
            SwapPressureMonitor.shared.endEpisodeOnLoadFailure(
                model: name,
                residentCount: modelCache.count
            )
            throw error
        }
    }

    // MARK: - Cache coordinator plumbing
    //
    // KV caching is package-owned by vmlx-swift — `CacheCoordinator`
    // selects model-aware cache types per layer (rotating for sliding-window
    // attention, paged for global attention, SSM state for Mamba layers),
    // sizes them based on the loaded model, and auto-flips into hybrid mode
    // when the first SSM slot is admitted.
    //
    // Per OSAURUS-INTEGRATION.md §"Coordinator-owned KV sizing", osaurus
    // adopts the four recommended knobs the library now ships defaults for:
    //
    //   - `usePagedCache: true`            — content-addressed paged blocks
    //                                        (multi-turn cache reuse path)
    //   - `defaultKVMode`                   — owned by vmlx
    //                                        `VMLXServerRuntimeSettings`.
    //                                        `engine_selected` resolves to
    //                                        automatic TurboQuant KV for
    //                                        ordinary full-history KV layers;
    //                                        DSV4/ZAYA/SSM/rotating caches
    //                                        keep their typed companion-state
    //                                        serializers and are not replaced
    //                                        by generic KV compression.
    //   - `defaultMaxKVSize: 65536`        — 64K ring window for slots that
    //                                        submit `maxKVSize: nil`. Matches
    //                                        the vmlx OSAURUS-PRODUCTION-
    //                                        REFERENCE-2026-05-01.md §6
    //                                        example. The prior 8192 value
    //                                        silently truncated long-context
    //                                        prompts (50K-token PDFs lost
    //                                        ~84% of attention context) past
    //                                        the 16K trigger. Worst-case
    //                                        wired memory at 65K × 88 layers
    //                                        × 8 KV-heads × 128 head_dim ×
    //                                        2 bytes (fp16) × 2 (K+V) ≈
    //                                        2.4 GB per slot on Mistral 3.5
    //                                        (largest layer count we ship);
    //                                        on TurboQuant KV steady state is
    //                                        much smaller. With
    //                                        `engine_selected`, ordinary KV
    //                                        layers use the vmlx automatic
    //                                        codec; the rotating cap only
    //                                        kicks in for prompts past 131K
    //                                        (65536 × 2.0), so small chats
    //                                        are unaffected.
    //   - `longPromptMultiplier: 2.0`      — cap kicks in only past 131K
    //                                        (65536 * 2.0) prompt tokens,
    //                                        so short and medium prompts
    //                                        keep full attention.
    //
    // Per-request explicit values still override these. We continue to
    // pass `modelKey` (per-model isolation) and `diskCacheDir` /
    // `enableDiskCache` (osaurus-managed disk path, sandbox-aware).
    // Everything else (`maxCacheBlocks`, `diskCacheMaxGB`, `pagedBlockSize`)
    // is left at the library default. Hybrid SSM companion snapshots are an
    // exception: the library default retains 50 fully materialized GPU-state
    // copies, so the app's Memory Safety mode must also bound that live LRU.

    /// Builds a `CacheCoordinatorConfig` with the overrides recommended
    /// by vmlx-swift's `OSAURUS-INTEGRATION.md` (Coordinator-owned KV
    /// sizing) plus osaurus's per-environment disk-path config. See the
    /// file-level comment for rationale on each knob.
    private nonisolated static func buildCacheCoordinatorConfig(
        modelName: String,
        weightsFingerprint: String,
        cacheTopology: ModelCacheTopologySnapshot? = nil,
        settings: VMLXServerRuntimeSettings
    ) -> CacheCoordinatorConfig {
        // Build the live cache coordinator from the RESOLVED memory-safety
        // plan's cache, not the raw snapshot, so the RAM-safety slider actually
        // governs the live KV/context cap and prefix-memory limits. With a nil
        // cap seed the slider profile resolves it (safe_auto 65536 / strict
        // 16384 / performance 131072); an explicit user cap still wins. Without
        // this, the coordinator used the raw cap (nil after the seed change =
        // uncapped) while the UI/displaySummary showed the resolved value, so
        // the two diverged and the slider never reached the coordinator.
        let resolvedPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings,
            host: MemoryStatus.snapshot()
        )
        var resolvedSettings = settings
        resolvedSettings.cache = resolvedPlan.cache
        let diskCacheDir = Self.cacheDiskDirectoryOverride(for: resolvedSettings.cache)
        if let diskCacheDir {
            OsaurusPaths.ensureExistsSilent(diskCacheDir)
        }
        let diskProbeFailure = diskCacheDir.flatMap(diskCacheProbeFailure)
        let diskDirUsable = diskCacheDir != nil && diskProbeFailure == nil
        if let diskCacheDir, let diskProbeFailure {
            // `.error`, not `.warning`: this is not a tuning detail. It removes
            // the only prefix-reuse tier for paged-incompatible models, so the
            // user sees every tool round cold-prefill the whole transcript.
            // Name the path AND the reason so it is fixable without a bisect.
            genLog.error(
                """
                buildCacheCoordinatorConfig: disk cache dir NOT WRITABLE — prefix caching \
                is disabled and every request will re-prefill from scratch. \
                path=\(diskCacheDir.path, privacy: .public) \
                reason=\(diskProbeFailure, privacy: .public)
                """
            )
        }

        // The Metal `notifyExternalReferencesNonZeroOnDealloc` crash on the
        // `Cache disk hit … prefilling 0 remaining` path is fixed upstream
        // in vmlx-swift `0756dc0` ("close trim-path Metal lifecycle crash
        // on full disk-cache hit") — the trimmed compiled-cache list is now
        // forced to realize before its underlying Metal buffers go out of
        // scope. Now wired in through the `0e22eba` pin. The
        // `eval_http_stability.py` suite is the regression check; re-run on
        // any future pin bump that touches the CacheCoordinator restore path.
        //
        // L2 disk-cache modelKey fingerprint includes the KV mode tag and
        // native cache-topology tags so runtime upgrades cannot serve stale
        // entries encoded under a different serializer contract. This matters
        // for path-dependent caches such as DSV4's SWA+CSA+HSA pool and
        // ZAYA's CCA state: a content hash alone proves prompt identity, not
        // cache-layout compatibility.
        let effectiveDefaultKVMode = defaultKVMode(
            for: resolvedSettings.cache,
            modelName: modelName,
            cacheTopology: cacheTopology
        )
        let kvModeTag = cacheKVModeTag(
            for: resolvedSettings.cache,
            modelName: modelName,
            cacheTopology: cacheTopology
        )
        let scopedKey = Self.cacheCoordinatorModelKey(
            modelName: modelName,
            kvModeTag: kvModeTag,
            weightsFingerprint: weightsFingerprint,
            cacheTopology: cacheTopology,
            deepseekV4ActivationQAT:
                resolvedSettings.effectivePerformance.deepseekV4ActivationQAT,
            tiedHeadCodec: resolvedSettings.effectivePerformance.tiedHeadCodec
        )

        // Delegate the full coordinator config to vmlx's spec'd builder
        // so every cache field set in the Server settings pages
        // (prefix, paged, block disk, legacy disk, SSM rederive, KV
        // codec, defaultMaxKVSize, longPromptMultiplier) flows into
        // BatchEngine. The diskCacheDirectory override is either the
        // user-configured disk directory or the writable Osaurus default;
        // when that path is unusable, disable disk cache instead of letting
        // vmlx fall back to a different implicit location.
        let baseSSMMaxEntries = Self.ssmCompanionEntryLimit(
            for: resolvedSettings.memorySafety.mode
        )
        let effectiveSSMMaxEntries =
            (resolvedSettings.cache.prefix.enabled && resolvedSettings.cache.pagedKV.enabled)
            ? max(baseSSMMaxEntries, 16)
            : baseSSMMaxEntries
        var config = resolvedSettings.cacheCoordinatorConfig(
            modelKey: scopedKey,
            diskCacheDirectory: diskDirUsable ? diskCacheDir : nil,
            ssmMaxEntries: effectiveSSMMaxEntries
        )
        config.defaultKVMode = effectiveDefaultKVMode
        if config.residentEntryBytes == 0 {
            let diskCapBytes =
                config.enableDiskCache
                ? DiskCacheCapPolicy.byteLimit(gigabytes: config.diskCacheMaxGB)
                : nil
            config.residentEntryBytes = Self.keepCacheInRAMResidentByteBudget(
                for: resolvedSettings,
                explicitMemoryLimitMB: settings.cache.prefix.memoryLimitMB,
                physicalMemoryBytes: resolvedPlan.resolvedPhysicalMemoryBytes,
                diskCapBytes: diskCapBytes
            )
        }
        if diskCacheDir != nil, !diskDirUsable {
            config.enableDiskCache = false
            config.diskCacheDir = nil
        }
        return config
    }

    /// Bound the in-memory hybrid/linear-attention companion LRU with the same
    /// user-visible Memory Safety mode that governs load and allocator caps.
    ///
    /// Each entry is a materialized GPU snapshot, not lightweight metadata.
    /// Bonsai/Qwen 3.5 retained several hundred MiB per boundary under the
    /// library default of 50, allowing ordinary multi-turn chat plus a Thinking
    /// toggle to grow back to the model's full on-disk size even though Safe
    /// Auto visibly promised a bounded plan. Disk L2 remains available for
    /// older boundaries; the small live LRU keeps the newest cross-turn states.
    nonisolated static func ssmCompanionEntryLimit(
        for mode: VMLXMemorySafetyMode
    ) -> Int {
        switch mode {
        case .performance, .diagnosticDangerous:
            return 50
        case .balanced:
            return 8
        case .safeAuto:
            return 2
        case .strict:
            return 1
        }
    }

    /// Keep configured-root usage visible even while reuse is disabled.
    nonisolated static func diskCacheDirectoryForDisplay(for cache: VMLXServerCacheSettings) -> URL {
        let path = !cache.pagedKV.enabled && !cache.blockDisk.enabled && cache.legacyDisk.enabled
            ? cache.legacyDisk.directory : cache.blockDisk.directory
        return resolvedServerRuntimeDirectory(path) ?? OsaurusPaths.diskKVCache()
    }

    nonisolated static func cacheDiskDirectoryOverride(
        for cache: VMLXServerCacheSettings
    ) -> URL? {
        guard cache.prefix.enabled else { return nil }

        let directory: String?
        if cache.pagedKV.enabled {
            guard cache.blockDisk.enabled else { return nil }
            directory = cache.blockDisk.directory
        } else if cache.blockDisk.enabled {
            directory = cache.blockDisk.directory
        } else {
            guard cache.legacyDisk.enabled else { return nil }
            directory = cache.legacyDisk.directory
        }

        return resolvedServerRuntimeDirectory(directory) ?? OsaurusPaths.diskKVCache()
    }

    private nonisolated static func resolvedServerRuntimeDirectory(_ path: String?) -> URL? {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines),
            !path.isEmpty
        else { return nil }
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(suffix, isDirectory: true)
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Stable fingerprint for the effective live KV codec. Appended to
    /// the L2 disk-cache model key so a mid-session change to the
    /// actual KV representation doesn't serve stale entries.
    nonisolated static func isDeepSeekModelName(_ modelName: String) -> Bool {
        let lower = modelName.lowercased()
        return lower.contains("deepseek") || lower.contains("dsv4") || lower.contains("dsv3")
    }

    nonisolated static func defaultKVMode(
        for cache: VMLXServerCacheSettings,
        modelName: String,
        cacheTopology: ModelCacheTopologySnapshot? = nil
    ) -> KVQuantizationMode {
        switch cache.liveKVCodec {
        case .engineSelected, .int8:
            // Default INT8 affine KV (bits=8, groupSize=64) across eligible non-DeepSeek families
            // (Qwen 27B/35B, Bonsai, Qwen3/3.5, Gemma4, Llama, Mistral, etc.) for BOTH SSD-backed
            // (1.88x smaller/faster per-tool-call wait) and In-RAM caching. DeepSeek retains its
            // specialized SWA/CSA/HSA pool untouched; TurboQuant remains strictly opt-in.
            if isDeepSeekModelName(modelName) {
                return .none
            }
            return .affine(bits: 8, groupSize: 64)
        case .native, .none:
            return .none
        case .fp8:
            // FP8 / TurboQuant remain opt-in and gated on In-RAM Cache (`prefix.enabled && pagedKV.enabled`).
            guard cache.prefix.enabled && cache.pagedKV.enabled else { return .none }
            return .fp8
        case .turboQuant:
            guard cache.prefix.enabled && cache.pagedKV.enabled else { return .none }
            return cache.defaultKVMode
        }
    }

    nonisolated static func cacheKVModeTag(
        for cache: VMLXServerCacheSettings,
        modelName: String,
        cacheTopology: ModelCacheTopologySnapshot? = nil
    ) -> String {
        switch defaultKVMode(for: cache, modelName: modelName, cacheTopology: cacheTopology) {
        case .none:
            return "fp16"
        case .affine(let bits, let groupSize):
            return "affine(\(bits),\(groupSize))"
        case .fp8:
            return "fp8"
        case .turboQuant(let keyBits, let valueBits):
            return "turbo(\(keyBits),\(valueBits))"
        }
    }

    nonisolated static func shouldUseTurboQuantByDefault(
        modelName: String,
        cacheTopology: ModelCacheTopologySnapshot? = nil
    ) -> Bool {
        // POLICY (Eric directive 2026-06-12): TurboQuant KV is NEVER enabled
        // automatically for ANY family. `liveKVCodec=engineSelected` (the
        // shipped default) therefore resolves to native fp16 KV for every
        // model.
        //
        // This host gate and the pinned vMLX settings default both resolve
        // engine-selected to native KV. Previously this gate returned true
        // for full-KV families (MiniMax) and for any topology with KV layers
        // and no rotating/hybrid layers — which silently force-enabled
        // TurboQuant on multiple families. TurboQuant's per-step
        // compress/decompress cost outweighs its RAM savings at the context
        // lengths Osaurus serves and measurably regresses decode:
        //   Gemma 4 26B-A4B MXFP4  92.3 -> 54.0 tok/s  (-42%)
        //   Gemma 4 12B    MXFP4   48.6 -> 34.5 tok/s  (-29%)
        // (M5 Max RunBench, greedy, kvMode none vs tq33, 2026-06-12). Every
        // rotating/SWA/full-KV family pays the same tax. The Gemma SWA
        // regression was the visible symptom of a blanket problem; the blanket
        // fix is to never auto-select TurboQuant for anyone.
        //
        // TurboQuant remains fully available on demand via an explicit
        // `cache.liveKVCodec=turboQuant` setting — that path bypasses this
        // function entirely (see `defaultKVMode`), so opting in is unaffected.
        // A kernel-level TurboQuant encode/decode optimization is a separate
        // future lane; until it lands and a per-family proof row exists, the
        // engine default stays native fp16.
        //
        // `modelName`/`cacheTopology` are retained for signature/test
        // stability and future per-family opt-in proof rows; intentionally
        // unused while the blanket-off policy holds.
        _ = modelName
        _ = cacheTopology
        return false
    }

    /// Identity of the weights on disk, cheap enough to recompute on every load.
    ///
    /// The prefix cache is keyed by model *name*, and a name is not an identity: a
    /// re-quantized bundle installed over the old one (MXFP4 -> MXFP8, a re-bake,
    /// any weight edit) keeps its name, its layer count, its head dims and its KV
    /// mode — every tag the key carried. The key was therefore byte-identical
    /// across the swap, and the new weights would restore the OLD weights' KV and
    /// continue generating from activations that never came from them. Silent, and
    /// exactly the kind of thing that reads as "the quant is bad".
    ///
    /// `stat` per shard, not a content hash: digesting 94 GB on every load is not
    /// affordable, and (size, mtime) over the shard set already changes on any real
    /// re-bake. This is a cache *invalidation* key, not a security boundary — the
    /// cost of a false miss is one slow prefill, so erring toward missing is right.
    nonisolated static func weightsFingerprint(for directory: URL) -> String {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            // Unreadable bundle: fall back to a value that never matches a previous
            // load, so we take a cold prefill rather than risk a wrong-weights hit.
            return "unknown-\(UUID().uuidString)"
        }

        // Weights and the files that change how they are interpreted. A tokenizer or
        // config edit changes token ids / rope / quant metadata, which invalidates a
        // stored KV just as surely as a weight edit does.
        let interesting = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasSuffix(".safetensors")
                || name == "config.json"
                || name == "jang_config.json"
                || name == "tokenizer.json"
                || name == "tokenizer_config.json"
        }

        let parts =
            interesting
            .map { url -> String in
                // JANG normalization/storage declarations alter activations without
                // changing weight files. Hash this small sidecar so even a same-size
                // edit with a preserved timestamp invalidates old KV/SSM state.
                if url.lastPathComponent == "jang_config.json" {
                    guard let data = try? Data(contentsOf: url) else {
                        return "jang_config.json:unreadable:\(UUID().uuidString)"
                    }
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    return "jang_config.json:sha256:\(digest)"
                }
                let values = try? url.resourceValues(forKeys: [
                    .fileSizeKey, .contentModificationDateKey,
                ])
                let size = values?.fileSize ?? -1
                let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? -1
                return "\(url.lastPathComponent):\(size):\(Int(mtime))"
            }
            .sorted()

        guard !parts.isEmpty else { return "empty" }

        // FNV-1a, not `hashValue`: Swift seeds `Hasher` per process, so a
        // `hashValue`-derived key would differ on every launch and the prefix cache
        // would never hit again — trading a correctness bug for a performance one.
        // This must be stable across launches and across machines.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in parts.joined(separator: "|").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    /// Match the loader's optional tied-head policy, including explicit bench
    /// overrides. Conservatively separate codecs even for bundles whose shipped
    /// head is already quantized and therefore ignores the optional conversion.
    nonisolated static func tiedHeadCacheIdentity(
        codec: VMLXTiedHeadCodec,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let quantization = codec.quantization
        let bits = environment["VMLX_QUANT_TIED_HEAD_BITS"].flatMap(Int.init)
            ?? quantization?.bits
        guard let bits, bits > 0 else {
            return "tied-head=as-shipped;activation=source-dtype-v1"
        }
        let groupSize = environment["VMLX_QUANT_TIED_HEAD_GS"].flatMap(Int.init)
            ?? quantization?.groupSize ?? 64
        return "tied-head=q\(bits)-gs\(groupSize);activation=source-dtype-v1"
    }

    nonisolated static func cacheCoordinatorModelKey(
        modelName: String,
        kvModeTag: String,
        weightsFingerprint: String,
        cacheTopology: ModelCacheTopologySnapshot? = nil,
        deepseekV4ActivationQAT: Bool = false,
        tiedHeadCodec: VMLXTiedHeadCodec = .fp16Passthrough
    ) -> String {
        var tags = [
            modelName,
            // A name is not an identity — see `weightsFingerprint(for:)`. Without
            // this, re-baking a pack under the same name serves the old pack's KV.
            "weights=\(weightsFingerprint)",
            "kv=\(kvModeTag)",
            // vmlx `TQDiskSerializer.currentFormatVersion == 2` at the
            // pinned runtime. Keep this in the host key so older L2 records
            // cannot cross serializer generations after an app update.
            "cachefmt=2",
            // Restore semantics are part of the cache contract too. The
            // paired vmlx fix materializes full-hit trim mutations before
            // the one-token seed forward on the B=1 TokenIterator path.
            "restore=fullhit-trim-eval1",
            // Dedicated prefill warmups now preserve exact boundaries only for
            // fully restorable topologies. Recurrent hybrids persist an N-1
            // processor-proven seed instead; older exact Ornith warmup records
            // can replay a prior tool turn after reasoning-mode changes, so
            // keep every previous record outside this cache namespace.
            "warmup=recurrent-safe-seed-v2",
            // Optional tied embedding quantization changes both input embeddings
            // and stored attention state. Retain the legacy host contract tag
            // for unrelated-model cache compatibility. Runtime topology now adds
            // the actual loaded head's materialisation, codec and output dtype;
            // that identity isolates state affected by the ordering correction.
            tiedHeadCacheIdentity(codec: tiedHeadCodec),
        ]

        if let cacheTopology {
            tags.append("topology=real")
            tags.append(contentsOf: cacheTopology.topologyTags)
        }

        let isDSV4CacheTopology =
            ModelFamilyNames.isDSV4Family(modelName)
            || (cacheTopology?.hybridPoolLayerCount ?? 0) > 0
        if isDSV4CacheTopology {
            tags.append("layers=deepseekV4")
            tags.append("prefix=hybrid-pool-disk")
            // Legacy tag: no current decode behavior backs it. Kept verbatim for cache
            // compatibility; removing or renaming it would change the cache identity and
            // orphan every stored DSV4 entry.
            tags.append("decode=max-rp110")
            // Activation-QAT changes every attention/cache activation from
            // token zero. Its stored SWA/CSA/HSA state is therefore not valid
            // under the other graph, even when prompt, weights, and KV codec
            // are identical.
            tags.append("activation-qat=\(deepseekV4ActivationQAT ? "on" : "off")")
        } else if ModelFamilyNames.isZayaFamily(modelName) {
            tags.append("layers=zayaCCA")
            tags.append("prefix=path-dependent-disk")
        } else if Self.isKnownHybridModel(name: modelName)
            || cacheTopology?.requiresRecurrentSSMCompanionState == true
        {
            // The loaded topology catches hybrids whose bundle id names no
            // known family (fine-tunes such as Holo4 or NorthCUA on qwen3_5).
            tags.append("layers=hybrid-ssm")
        }

        if ModelFamilyNames.isNemotronOmniFamily(modelName) {
            tags.append("media=omni-audio-video")
        }

        return tags.joined(separator: "|")
    }

    /// Best-effort writability probe for the disk cache directory. Uses a
    /// tempfile round-trip rather than `FileManager.isWritableFile(atPath:)`
    /// so symlinks / ACLs / out-of-disk conditions are caught.
    private nonisolated static func isDirectoryWritable(_ url: URL) -> Bool {
        diskCacheProbeFailure(url) == nil
    }

    /// Probe the disk-cache directory, returning a human-readable reason when
    /// it is not writable.
    ///
    /// This used to be a bare `Bool` that swallowed the underlying error, and
    /// a failure here silently forces the whole runtime to memory-only. For a
    /// paged-incompatible model (DSV4) the disk tier is the ONLY prefix-reuse
    /// mechanism, so that silent downgrade removes prefix caching entirely and
    /// presents as an agent loop that re-prefills the full transcript every
    /// tool round — with nothing in the logs naming the cause.
    ///
    /// Observed live 2026-08-02: `~/.osaurus/cache` had been created
    /// root-owned, every probe write failed with EACCES, and the trace showed
    /// zero stores and zero hits across an entire session. Reporting the errno
    /// and the directory's owner turns that from an invisible performance
    /// cliff into a one-line diagnosis.
    nonisolated static func diskCacheProbeFailure(_ url: URL) -> String? {
        let probe = url.appendingPathComponent(".osaurus_write_probe_\(UUID().uuidString)")
        do {
            try Data().write(to: probe)
            try? FileManager.default.removeItem(at: probe)
            return nil
        } catch {
            var detail = (error as NSError).localizedDescription
            if let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path),
                let owner = attributes[.ownerAccountName] as? String
            {
                let permissions =
                    (attributes[.posixPermissions] as? NSNumber)
                    .map { String($0.intValue, radix: 8) } ?? "?"
                detail += " (owner=\(owner) mode=\(permissions), current user=\(NSUserName()))"
            }
            return detail
        }
    }

    /// Installs (or reconfigures) the cache coordinator on a loaded holder.
    /// Per-agent `keepCacheInRAM` overrides `cache.pagedKV.enabled` without mutating the shared
    /// Server store, keeping ordinary default loads off the paged RAM cache.
    nonisolated static func effectiveCache(
        _ base: VMLXServerCacheSettings,
        keepCacheInRAM: Bool?
    ) -> VMLXServerCacheSettings {
        var resolved = base
        if let keepCacheInRAM {
            if keepCacheInRAM {
                resolved.prefix.enabled = true
            }
            resolved.pagedKV.enabled = keepCacheInRAM
        }
        return resolved
    }

    nonisolated static func effectiveCacheSettings(
        inheriting base: VMLXServerRuntimeSettings,
        keepCacheInRAM: Bool?
    ) -> VMLXServerRuntimeSettings {
        var resolved = base
        resolved.cache = effectiveCache(base.cache, keepCacheInRAM: keepCacheInRAM)
        return resolved
    }

    /// Background utility requests (title generation, follow-up suggestions, state extraction)
    /// that pass `keepCacheInRAM == nil` must never shut down `BatchEngine` or wipe an active
    /// interactive agent's resident RAM cache back to Server defaults between tool-call turns.
    nonisolated static func shouldReconfigureResidentCache(
        intent: ModelLoadIntent,
        keepCacheInRAM: Bool?
    ) -> Bool {
        !(intent == .background && keepCacheInRAM == nil)
    }

    /// Resident RAM budget for DiskCache when Keep Cache in RAM is enabled.
    /// Paged-incompatible topologies (ERNIE 5.5, DSV4, ZAYA) use DiskCache's resident RAM tier
    /// instead of paged blocks; paged-compatible models keep `residentByteBudget = 0` inside
    /// `CacheCoordinator` so RAM is never double-allocated.
    ///
    /// Honors an explicit user `memoryLimitMB` when provided; otherwise scales from the
    /// Memory Safety profile's `prefix.memoryPercent` (10% strict / 15% safeAuto & balanced /
    /// 20% performance of host RAM), bounded by the SSD disk cap when disk caching is active.
    nonisolated static func keepCacheInRAMResidentByteBudget(
        for settings: VMLXServerRuntimeSettings,
        explicitMemoryLimitMB: Int? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        diskCapBytes: Int? = nil
    ) -> Int {
        guard settings.cache.prefix.enabled, settings.cache.pagedKV.enabled else { return 0 }
        let isConstrainedHost = physicalMemoryBytes <= 24 * 1_073_741_824
        let minimumBytes = isConstrainedHost ? 256 * 1_048_576 : 512 * 1_048_576
        var budgetBytes: Int
        if let explicitMB = explicitMemoryLimitMB, explicitMB > 0 {
            budgetBytes = max(minimumBytes, explicitMB * 1_048_576)
        } else if let pct = settings.cache.prefix.memoryPercent, pct.isFinite, pct > 0 {
            let clampedPct = min(pct, 50.0)
            let scaled = UInt64(Double(physicalMemoryBytes) * clampedPct / 100.0)
            budgetBytes = max(minimumBytes, Int(clamping: scaled))
            if isConstrainedHost {
                // On 16-24 GB Macs, cap automatic RAM prefix cache at 1 GiB so enabling
                // "Keep cache in RAM" alongside a 9.5-10 GB model stays below the Metal
                // wired working-set limit without starving active decode scratch.
                let constrainedCeiling = physicalMemoryBytes <= 18 * 1_073_741_824 ? 512 * 1_048_576 : 1_024 * 1_048_576
                budgetBytes = min(budgetBytes, constrainedCeiling)
            }
        } else {
            let fallbackMB = max(512, settings.cache.prefix.memoryLimitMB ?? 4096)
            budgetBytes = fallbackMB * 1_048_576
            if isConstrainedHost {
                let constrainedCeiling = physicalMemoryBytes <= 18 * 1_073_741_824 ? 512 * 1_048_576 : 1_024 * 1_048_576
                budgetBytes = min(budgetBytes, constrainedCeiling)
            }
        }
        if let diskCapBytes, diskCapBytes > 0 {
            budgetBytes = min(budgetBytes, diskCapBytes)
        }
        return budgetBytes
    }

    /// Registers interactive main-chat session IDs so SSD disk-cache eviction
    /// protects the user's active conversation(s) from displacement by subagents,
    /// workflows, scheduled jobs, or API traffic.
    nonisolated static func setProtectedDiskCacheChains(_ chainIds: Set<String>) {
        CacheCoordinator.setProtectedChains(chainIds)
        if let trex = LocalRuntimeBackends.trexText {
            Task { await trex.setProtectedChains(chainIds) }
        }
    }

    /// Async counterpart that updates protected conversation chains across both
    /// vMLX and TREX before returning.
    func updateProtectedChains(_ chainIds: Set<String>) async {
        CacheCoordinator.setProtectedChains(chainIds)
        if let trex = LocalRuntimeBackends.trexText {
            await trex.setProtectedChains(chainIds)
        }
    }

    /// Next-token probability probe delegated to the active TREX backend.
    /// Already-resident TREX models are reused with zero residency side effects;
    /// cold probes go through standard TREX admission, strict-single-model
    /// serialization, residency tracking, and idle-residency scheduling.
    public func probeNextToken(
        _ request: LocalNextTokenProbeRequest
    ) async throws -> LocalNextTokenProbeResult {
        guard let trex = LocalRuntimeBackends.trexText else {
            throw LocalRuntimeUnsupportedError(
                engine: .vmlx,
                reason: "Next-token probability probing requires the TREX runtime"
            )
        }
        let activityID = UUID()
        let activitySource = ChatExecutionContext.currentRequestSource ?? .httpAPI
        let activitySessionID = ChatExecutionContext.currentSessionId
        if let existingKey = residentKey(matching: request.modelName),
            trexResidentModels.contains(existingKey)
        {
            await InferenceActivityRegistry.shared.begin(
                id: activityID,
                modelName: existingKey,
                source: activitySource,
                sessionID: activitySessionID,
                phase: .prefilling
            )
            do {
                var reusedRequest = request
                reusedRequest.modelName = existingKey
                let result = try await trex.probeNextToken(reusedRequest)
                await InferenceActivityRegistry.shared.finish(id: activityID)
                return result
            } catch {
                await InferenceActivityRegistry.shared.finish(id: activityID)
                throw error
            }
        }
        let installed = ModelManager.findInstalledModel(named: request.modelName)
        let canonicalName = installed?.name ?? request.modelName
        let modelId = installed?.id ?? request.modelName
        let resolvedDirectory = try request.directory
            ?? resolveLocalDirectoryForTrex(modelId: modelId, modelName: canonicalName)
        await InferenceActivityRegistry.shared.begin(
            id: activityID,
            modelName: canonicalName,
            source: activitySource,
            sessionID: activitySessionID,
            phase: .loading
        )
        do {
            _ = try await ensureTrexLoadedForRuntime(
                trex,
                modelId: modelId,
                modelName: canonicalName,
                directory: resolvedDirectory,
                intent: .interactive,
                restoreOwnershipToken: nil,
                keepCacheInRAM: nil,
                auxiliaryCacheIntent: true,
                suppressProgressUI: true,
                sessionId: nil
            )
            await InferenceActivityRegistry.shared.update(id: activityID, phase: .prefilling)
            var probeReq = request
            probeReq.modelName = canonicalName
            probeReq.directory = resolvedDirectory
            let result = try await trex.probeNextToken(probeReq)
            if await ModelLease.shared.count(for: canonicalName) == 0 {
                await scheduleIdleResidency(for: canonicalName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            return result
        } catch {
            if isResidentInRuntime(canonicalName), await ModelLease.shared.count(for: canonicalName) == 0 {
                await scheduleIdleResidency(for: canonicalName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            throw error
        }
    }

    /// Prefix-trie candidate choice probe delegated to the active TREX backend.
    /// Already-resident TREX models are reused with zero residency side effects;
    /// cold probes go through standard TREX admission, strict-single-model
    /// serialization, residency tracking, and idle-residency scheduling.
    public func probeChoice(
        _ request: LocalChoiceProbeRequest
    ) async throws -> LocalChoiceProbeResult {
        guard let trex = LocalRuntimeBackends.trexText else {
            throw LocalRuntimeUnsupportedError(
                engine: .vmlx,
                reason: "Choice probability probing requires the TREX runtime"
            )
        }
        let activityID = UUID()
        let activitySource = ChatExecutionContext.currentRequestSource ?? .httpAPI
        let activitySessionID = ChatExecutionContext.currentSessionId
        if let existingKey = residentKey(matching: request.modelName),
            trexResidentModels.contains(existingKey)
        {
            await InferenceActivityRegistry.shared.begin(
                id: activityID,
                modelName: existingKey,
                source: activitySource,
                sessionID: activitySessionID,
                phase: .prefilling
            )
            do {
                var reusedRequest = request
                reusedRequest.modelName = existingKey
                let result = try await trex.probeChoice(reusedRequest)
                await InferenceActivityRegistry.shared.finish(id: activityID)
                return result
            } catch {
                await InferenceActivityRegistry.shared.finish(id: activityID)
                throw error
            }
        }
        let installed = ModelManager.findInstalledModel(named: request.modelName)
        let canonicalName = installed?.name ?? request.modelName
        let modelId = installed?.id ?? request.modelName
        let resolvedDirectory = try request.directory
            ?? resolveLocalDirectoryForTrex(modelId: modelId, modelName: canonicalName)
        await InferenceActivityRegistry.shared.begin(
            id: activityID,
            modelName: canonicalName,
            source: activitySource,
            sessionID: activitySessionID,
            phase: .loading
        )
        do {
            _ = try await ensureTrexLoadedForRuntime(
                trex,
                modelId: modelId,
                modelName: canonicalName,
                directory: resolvedDirectory,
                intent: .interactive,
                restoreOwnershipToken: nil,
                keepCacheInRAM: nil,
                auxiliaryCacheIntent: true,
                suppressProgressUI: true,
                sessionId: nil
            )
            await InferenceActivityRegistry.shared.update(id: activityID, phase: .prefilling)
            var probeReq = request
            probeReq.modelName = canonicalName
            probeReq.directory = resolvedDirectory
            let result = try await trex.probeChoice(probeReq)
            if await ModelLease.shared.count(for: canonicalName) == 0 {
                await scheduleIdleResidency(for: canonicalName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            return result
        } catch {
            if isResidentInRuntime(canonicalName), await ModelLease.shared.count(for: canonicalName) == 0 {
                await scheduleIdleResidency(for: canonicalName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            throw error
        }
    }

    /// Snapshot of currently protected interactive disk-cache chain IDs.
    nonisolated static var protectedDiskCacheChains: Set<String> {
        CacheCoordinator.protectedChains
    }

    private nonisolated static func installCacheCoordinator(
        on holder: SessionHolder,
        keepCacheInRAM: Bool? = nil
    ) async {
        let cacheTopology = await holder.container.cacheTopologySnapshot()
        holder.cacheTopology = cacheTopology
        let settings = effectiveCacheSettings(
            inheriting: ServerRuntimeSettingsStore.snapshot(),
            keepCacheInRAM: keepCacheInRAM
        )
        let cacheConfig = buildCacheCoordinatorConfig(
            modelName: holder.name,
            weightsFingerprint: holder.weightsFingerprint,
            cacheTopology: cacheTopology,
            settings: settings
        )
        holder.cacheSettings = settings.cache
        holder.keepCacheInRAMOverride = keepCacheInRAM
        await holder.container.enableCachingAsync(config: cacheConfig)
        let topologyTags = cacheTopology.topologyTags.joined(separator: ",")

        genLog.info(
            "installCacheCoordinator: enabled for \(holder.name, privacy: .public) paged_ram=\(settings.cache.pagedKV.enabled, privacy: .public) resident_mb=\(cacheConfig.residentEntryBytes / 1_048_576, privacy: .public) disk=\(cacheConfig.enableDiskCache, privacy: .public) hybrid=\(cacheTopology.requiresSSMCompanionState, privacy: .public) topology=\(topologyTags, privacy: .public) kv_cap=\(cacheConfig.defaultMaxKVSize ?? -1, privacy: .public) long_prompt_mult=\(cacheConfig.longPromptMultiplier, privacy: .public) (slider-resolved from memory-safety plan)"
        )
    }

    /// Substring-match against the families whose per-layer cache lists
    /// vmlx's `newCache(parameters:)` populates with `MambaCache` /
    /// `ArraysCache` slots. Lower-cased model_id, so picker forms (without
    /// the org prefix) match too.
    ///
    /// The list intentionally tracks model_type _families_, not exact ids,
    /// so new bundles in the same architecture (e.g. another Holo3 / Qwen
    /// 3.x MoE quant tier) flip the flag without a registry edit.
    nonisolated static func isKnownHybridModel(name: String) -> Bool {
        let lower = name.lowercased()
        // Mamba+Attn+MoE — Nemotron-3 / Omni / Cascade-2 / Hyper. vmlx
        // `Models/NemotronH.swift` allocates `MambaCache` slots for the
        // Mamba layers and standard KV for the attention layers; the
        // `SSMStateCache` companion covers the Mamba state.
        if lower.contains("nemotron-3") || lower.contains("nemotron-cascade")
            || lower.contains("nemotron_h") || lower.contains("nemotron-omni")
            || lower.contains("nemotron_omni")
        {
            return true
        }
        // Qwen 3.5 / 3.6 / 3.8 hybrid family (`qwen3_5` / `qwen3_5_moe`) covers Holo3 too.
        // vmlx `Models/Qwen35.swift` + `Qwen35JANGTQ.swift` allocate
        // `MambaCache` / `ArraysCache` for the linear-attention slots.
        if lower.contains("qwen3.5") || lower.contains("qwen3.6") || lower.contains("qwen3.8")
            || lower.contains("qwen3_5") || lower.contains("qwen3_6") || lower.contains("qwen3_8")
            || lower.contains("qwen35") || lower.contains("qwen36") || lower.contains("qwen38")
            || lower.contains("qwen4") || lower.contains("holo3") || lower.contains("holo-3")
        {
            return true
        }
        // Raptor 1.x (`qwen4_moe` hybrid: 30 GDN + 10 QSA + Layer-1 PLE). Earlier
        // Raptor 0.5/0.6/0.7 builds were non-Qwen4 architectures, so match v1+
        // explicitly without catching `raptor-0.7`.
        if lower.range(of: #"(^|/|[\-_])raptor[\-_ ]1(\.|$|[\-_/])"#, options: .regularExpression) != nil {
            return true
        }
        // Ornith (OsaurusAI 1.0 / 1.5) — same qwen3_5 / qwen3_5_moe model_type as
        // the block above (hybrid linear+full attention, `ArraysCache`
        // companion slots for the linear-attention layers) but the bundle
        // ids carry no "qwen" substring. 9B is the dense qwen3_5 variant,
        // 35B the qwen3_5_moe variant; both need the eager setHybrid flip
        // and the compiled-B=1-trace opt-out that the family already gets.
        if lower.contains("ornith") {
            return true
        }
        // Bonsai (prism-ml, OsaurusAI re-bakes) — qwen3_5 model_type dense
        // VL backbone (48 linear_attention + 16 full_attention layers →
        // `MambaCache` companion slots), but the bundle ids carry no "qwen"
        // substring — same situation as Ornith above. Without this entry the
        // family silently missed the eager hybrid flip, the compiled-decode
        // opt-out, and the `layers=hybrid-ssm` cache-key tag.
        if lower.contains("bonsai") {
            return true
        }
        // Qwen3-Next (qwen3_next model_type) — newer hybrid MoE that vmlx
        // dispatches via `Qwen3Next.swift`. Same `ArraysCache` companion
        // pattern as the 3.5 / 3.6 family.
        if lower.contains("qwen3-next") || lower.contains("qwen3_next")
            || lower.contains("qwen3next")
        {
            return true
        }
        // Bailing / Ling hybrid: Linear-Attn companion ArraysCache + MLA
        // cache. Covers `bailing_hybrid`, `bailing_moe_v2_5`, and the
        // explicit Ling-2.6 Flash bundles via `isLingFamily`.
        if lower.contains("bailing") || ModelFamilyNames.isLingFamily(name) {
            return true
        }
        // Zyphra ZAYA1 CCA-attention hybrid: per-layer caches contain
        // `ZayaCCACache` (KV + path-dependent conv_state + prev_hs). vmlx's
        // `extractSSMStates` / `restoreSSMStates` round-trips the CCA state
        // through the `SSMStateCache` companion, so eager `setHybrid(true)`
        // mirrors the Mamba families above. vmlx's BatchEngine auto-flips
        // on first ZayaCCACache slot admission; this is the parity flip
        // for the single-slot `Evaluate` path.
        if ModelFamilyNames.isZayaFamily(name) {
            return true
        }
        // Granite-MoE-Hybrid (granitemoehybrid model_type) — IBM Granite
        // hybrid Mamba+Attn-MoE. vmlx `Models/GraniteMoeHybrid.swift`
        // allocates `MambaCache` for the SSM layers. Match the collapsed
        // model_type AND the conventional bundle-id form
        // (`granite-3.0-moe-hybrid-7b` etc.) by looking for "granite"
        // alongside "moe-hybrid" / "moe_hybrid" — the conjunction guards
        // against false positives like `moe-hybridge` lacking the family
        // prefix.
        if lower.contains("granitemoehybrid") {
            return true
        }
        if lower.contains("granite")
            && (lower.contains("moe-hybrid") || lower.contains("moe_hybrid"))
        {
            return true
        }
        // Falcon-H1 (falcon_h1 model_type) — TII hybrid Mamba+Attn. vmlx
        // `Models/FalconH1.swift`. Match dash, underscore, AND collapsed
        // forms; reject `falcon-h11` / `falcon_h10` etc. with the
        // boundary regex below.
        if lower.range(
            of: #"(^|/)falcon[\-_]?h1([\-_].*)?$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // Baichuan-M1 (baichuan_m1 model_type) — Baichuan hybrid (linear +
        // sliding-window attention with Mamba mix). vmlx
        // `Models/BaichuanM1.swift`.
        if lower.range(
            of: #"(^|/)baichuan[\-_]?m1([\-_].*)?$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // Jamba (jamba_3b model_type) — AI21 hybrid Mamba+Attn-MoE. vmlx
        // `Models/Jamba.swift` allocates `MambaCache` slots. Match
        // `jamba-`, `jamba_`, and dot/digit forms; reject `jamba` alone
        // with the boundary regex.
        if lower.range(
            of: #"(^|/)jamba[\-_\.0-9]"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // LFM2 / LFM2.5 / LFM2-MoE (lfm2 / lfm2_moe model_types) —
        // Liquid Foundation Mamba hybrids. vmlx `Models/LFM2.swift` +
        // `LFM2MoE.swift`. Accept dot-versioned bundle ids such as
        // `LFM2.5-8B-A1B-JANG_2L` without opening the matcher to adjacent
        // sibling strings like `lfm21` or `lfm2x`.
        if lower.range(
            of: #"(^|/)lfm2(([\._-]?5)?([\-_].*)?)?$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // LFM3 (lfm3 / lfm3_vl / lfm3_audio / lfm3_omni): LFM2's short-conv layers
        // (MambaCache) interleaved with full and sliding-window attention.
        if lower.range(of: #"(^|/)lfm3([\-_].*)?$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    // MARK: - Generation driver

    /// Top-level dispatcher: loads the container, takes the model lease, and
    /// submits the request through `MLXBatchAdapter`. `BatchEngine` is the
    /// single MLX entry point — its actor loop is the serialization point
    /// for model access, so osaurus only needs `ModelLease` (held for the
    /// stream's lifetime to defer eviction) plus per-plugin in-flight caps
    /// in `PluginHostAPI`.
    ///
    /// `BatchEngine.generate` performs prefix fetch, KV restore, partial
    /// prefill, and post-generation cache store via the container-attached
    /// `CacheCoordinator` — osaurus does not need to plumb anything cache-
    /// related through this path.
    private func generateEventStream(
        chatBuilder: @Sendable () throws -> [MLXLMCommon.Chat.Message],
        rawPromptBuilder: (@Sendable () -> String)? = nil,
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool]?,
        toolChoice: ToolChoiceOption?,
        modelId: String,
        modelName: String
    ) async throws -> ModelRuntimeEventStream {
        let trace = parameters.ttftTrace
        trace?.mark("runtime_start")

        // No serialization gate against `activeGenerationTask` here:
        // `ModelLease` is the authoritative "is anyone still using the model"
        // signal (per the field's own doc on line 82-87 — "tracks at most one
        // task even when many are active — the lease drains the rest"), and
        // the lease + container-load discipline already block model-swap
        // teardown. Awaiting the previous generation here serialized
        // same-model overlapping requests *before* `MLXBatchAdapter.generate`
        // could submit them to vmlx's `BatchEngine`, defeating the
        // continuous-batching path that osaurus advertises as a feature.
        // Removed 2026-05-07 (vmlx pin b9da180 also adds engine-side
        // `isShutdown` defense in depth, so a stale handle landing during
        // unload now returns a `.cancelled` info instead of restarting GPU
        // work).
        if Task.isCancelled { throw CancellationError() }

        // Decode and validate media before loading weights or acquiring a
        // residency lease. A malformed attachment must fail this request,
        // never disappear and leave the model answering text-only.
        let chatBox = ChatMessageBox(try chatBuilder())

        let deletionAccess = try await beginModelDeletionProtectedAccess(
            modelID: modelId,
            modelName: modelName
        )
        defer { finishModelDeletionProtectedAccess(deletionAccess) }

        let activityID = parameters.activityID
        await InferenceActivityRegistry.shared.begin(
            id: activityID,
            modelName: modelName,
            source: parameters.activitySource,
            sessionID: parameters.sessionId,
            phase: modelCache[modelName] == nil ? .loading : .queued
        )

        // A generation inside a conversation loop keeps its model resident until the loop exits (tool waits,
        // permission prompts, the next step), not only until this generation ends.
        let conversationHold = registerConversationGeneration(modelName: modelName)
        genLog.info(
            "generateEventStream: start model=\(modelName, privacy: .public) conversationHold=\(conversationHold.map { String($0.id.uuidString.prefix(8)) } ?? "none", privacy: .public)"
        )
        await markModelActiveForResidency(modelName)
        // Ownership belongs only to the handoff that cold-published this
        // generation. If another surface later reuses it, that surface has
        // made the residency shared and the original handoff must no longer
        // be able to remove it during transition/final cleanup.
        if let key = residentKey(matching: modelName),
            var metadata = residentMetadata[key],
            let owner = metadata.childOwnershipToken,
            owner != ModelResidencyOwnershipContext.childOwnershipToken
        {
            metadata.childOwnershipToken = nil
            residentMetadata[key] = metadata
        }
        lastUseSource[modelName] = Self.resolvedResidencySource(
            existing: lastUseSource[modelName],
            incoming: parameters.requestSource,
            preserveExisting: parameters.preserveExistingResidencyOwner
        )
        if ChatExecutionContext.isVoiceCall {
            voiceCallTurnAt[modelName] = Date()
        }

        // Scoped start/finish around ONLY a cold container load. Hot
        // resident turns still call `loadContainer` to get the holder, but
        // that is a cache hit and must not flash the UI back to
        // "Loading Model..." on every message.
        let cfg = await getConfig().resolvingSpeculation(parameters.speculativeDecoding)
        await MLXBatchAdapter.recordPendingEffectiveGenerationSettings(
            modelName: modelName,
            modelId: modelId,
            generation: parameters,
            runtimeDefaults: cfg.generation,
            maxBatchSize: InferenceFeatureFlags.mlxBatchEngineMaxBatchSize
        )
        trace?.mark("load_container_start")
        let needsPreparation = modelCache[modelName].map {
            AgentSpeculationPolicy.requiresPreparation(
                previous: $0.preparedMTP, next: cfg.mtp, hasLoadedStrategy: $0.draftStrategy != nil)
        } ?? true
        let shouldReportModelLoad = needsPreparation && !parameters.suppressProgressUI
        if shouldReportModelLoad {
            InferenceProgressManager.shared.modelLoadWillStartAsync(
                sessionID: parameters.sessionId,
                reloadCause: modelCache[modelName] == nil ? unloadCauses[modelName] : nil
            )
        }
        // Warm-up requests stay out of the global progress HUD but publish
        // their load phase to the per-model side channel for the chip tooltip.
        if modelCache[modelName] == nil && parameters.suppressProgressUI {
            WarmupProgressHub.shared.modelLoadWillStart(model: modelName)
        }
        let holder: SessionHolder
        let requestStrategy: MLXLMCommon.DraftStrategy?
        do {
            holder = try await prepareContainer(
                id: modelId,
                name: modelName,
                intent: parameters.loadIntent,
                alignmentRepairActivity: parameters.authorizesAlignmentRepair(for: modelId)
                    ? activityID : nil,
                alignmentRepairSession: parameters.sessionId,
                mtp: cfg.mtp,
                keepCacheInRAM: parameters.keepCacheInRAM,
                pinForGeneration: true
            )
            // Settings may change without reloading weights (Auto ↔ manual
            // depth). Validate against the evidence belonging to this holder
            // before acquiring a stream lease or submitting GPU work.
            do {
                requestStrategy = try holder.nativeMTPAdmission.requestStrategy(loaded: holder.draftStrategy, mtp: cfg.mtp)
            } catch {
                await ModelLease.shared.release(modelName)
                throw error
            }
        } catch {
            await ModelResidencyManager.shared.cancel(modelName: modelName)
            if shouldReportModelLoad {
                InferenceProgressManager.shared.modelLoadDidFinishAsync(sessionID: parameters.sessionId)
            }
            if parameters.suppressProgressUI {
                WarmupProgressHub.shared.finish(model: modelName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            await scheduleIdleResidency(for: modelName)
            throw error
        }
        if shouldReportModelLoad {
            InferenceProgressManager.shared.modelLoadDidFinishAsync(sessionID: parameters.sessionId)
        }
        trace?.mark("load_container_done")

        if Task.isCancelled {
            await ModelLease.shared.release(modelName)
            await ModelResidencyManager.shared.cancel(modelName: modelName)
            if shouldReportModelLoad {
                await unload(name: modelName)
            } else {
                await scheduleIdleResidency(for: modelName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            throw CancellationError()
        }

        // prepareContainer already pinned this holder for the stream's lifetime.

        // `MLXLMCommon.Chat.Message` is non-Sendable but the message array
        // never escapes the producer task. Heap-box the snapshot so the
        // `@Sendable` closure passed to `MLXBatchAdapter` can capture it
        // without tripping the Sendable-capture diagnostic.
        let buildChat: @Sendable () -> [MLXLMCommon.Chat.Message] = { chatBox.messages }
        let buildTools: @Sendable () -> [[String: any Sendable]]? = {
            ModelRuntime.makeTokenizerTools(tools: tools, toolChoice: toolChoice)
        }

        await InferenceActivityRegistry.shared.update(id: activityID, phase: .prefilling)

        let prepared: MLXBatchAdapter.PreparedStream
        let generationAllocatorWindow = beginGenerationAllocatorWindowIfNeeded(
            holder: holder,
            requestStrategy: requestStrategy,
            source: "request"
        )
        do {
            prepared = try await MLXBatchAdapter.generate(
                modelName: modelName,
                modelId: modelId,
                container: holder.container,
                modelDefaults: holder.generationDefaults,
                buildChat: buildChat,
                buildToolsSpec: buildTools,
                buildRawPrompt: rawPromptBuilder,
                generation: parameters,
                toolChoice: toolChoice,
                stopSequences: stopSequences,
                draftStrategy: requestStrategy,
                nativeMTPRequested: cfg.mtp.mode != .off,
                nativeMTPLoadResolutionReason: holder.nativeMTPReason,
                runtime: cfg,
                maxBatchSize: InferenceFeatureFlags.mlxBatchEngineMaxBatchSize,
                onEngineDrained: { [weak self] in
                    await self?.finishGenerationAllocatorWindowIfNeeded(
                        generationAllocatorWindow, source: "engine_drained"
                    )
                }
            )
        } catch {
            if !parameters.suppressProgressUI {
                InferenceProgressManager.shared.prefillDidFinishAsync()
            } else {
                WarmupProgressHub.shared.finish(model: modelName)
            }
            await ModelLease.shared.release(modelName)
            await scheduleIdleResidency(for: modelName)
            finishGenerationAllocatorWindowIfNeeded(generationAllocatorWindow, source: "setup_error")
            await InferenceActivityRegistry.shared.finish(id: activityID)
            throw error
        }

        trace?.set("promptTokens", prepared.promptTokens.count)
        genLog.info(
            "generateEventStream: stream created tokenCount=\(prepared.promptTokens.count, privacy: .public)"
        )

        // Wrap the producer task so the lease is released when the stream
        // finishes (success or cancellation). The adapter's producer task
        // forwards Swift cancellation into the upstream stream.
        let innerProducer = prepared.genTask
        let genID = allocateGenerationTaskID()
        let activeTask = Task<Void, Never> {
            await withTaskCancellationHandler {
                await innerProducer.value
            } onCancel: {
                innerProducer.cancel()
            }
            finishGenerationAllocatorWindowIfNeeded(generationAllocatorWindow, source: "outer_completion")
            await ModelLease.shared.release(modelName)
            await self.scheduleIdleResidency(for: modelName)
            self.clearGenerationTask(id: genID)
            await InferenceActivityRegistry.shared.finish(id: activityID)
            Task { await self.refreshAutomaticDiskCacheCapsIfDue() }
        }
        activeGenerationTasks[genID] = ActiveGenerationRecord(modelName: modelName, task: activeTask)
        await InferenceActivityRegistry.shared.installCancellation(id: activityID) {
            activeTask.cancel()
        }

        let events = GenerationEventMapper.map(
            events: prepared.stream,
            modelName: modelName,
            promptTokenCount: prepared.promptTokens.count,
            reasoningBudget: prepared.reasoningBudget,
            trace: trace,
            suppressProgressUI: parameters.suppressProgressUI,
            // Background housekeeping (follow-up suggestions, titles) must not
            // stomp the user's turn in the speculative-decoding readout.
            recordMTPLastRun: parameters.loadIntent == .interactive,
            // What a handled Metal failure report says about THIS request:
            // the decode path it was resolved to (AR / native_mtp:dN /
            // dflash2), its configured depth, and the bundle's volume kind.
            // The disk-fetch sample stays unset until the vmlx pin exposes
            // `DiskCacheStats.lastFetchPayloadBytes` / `lastFetchMs`.
            failureRequestContext: GenerationEventMapper.FailureRequestContext(
                decodePath: Self.describeDraftStrategy(requestStrategy),
                configuredDepth: Self.nativeMTPDepth(requestStrategy),
                modelVolumeKind: holder.modelVolumeKind
            ),
            onConsumerCancellation: {
                // Cancel this exact generation wrapper, not every request
                // using the same model. The wrapper drains the direct vmlx
                // producer and releases this stream's ModelLease before a
                // residency restore can evict the child model.
                activeTask.cancel()
            },
            onFirstModelOutput: {
                // The FIRST emitted output closes the cold load's
                // swap-attribution window (issue #2501): swap growth during
                // load, prefill, and TTFT is attributed to the model; growth
                // after decode starts is not. Firing this before
                // `MLXBatchAdapter.generate` would close the window before
                // any prefill work happened. Later calls no-op.
                SwapPressureMonitor.shared.noteFirstOutput(model: modelName)
                Task {
                    await InferenceActivityRegistry.shared.update(
                        id: activityID,
                        phase: .generating
                    )
                }
            },
            onCompletionInfo: {
                Task {
                    await InferenceActivityRegistry.shared.update(
                        id: activityID,
                        phase: .finishing
                    )
                }
            }
        )
        return ModelRuntimeEventStream(events: events, waitForProducerDrain: {
            await withTaskCancellationHandler {
                await activeTask.value
            } onCancel: {
                activeTask.cancel()
            }
        })
    }

    // MARK: - New message-based (OpenAI ChatMessage) APIs

    /// Convert a list of `ServiceToolInvocation`s into the throw shape
    /// `respondWithTools` / `streamWithTools` clients expect: nothing for an
    /// empty list, the single invocation directly for one (backwards
    /// compatibility with consumers that catch `ServiceToolInvocation`),
    /// and a `ServiceToolInvocations` batch for two or more.
    private nonisolated static func throwIfTools(
        _ invs: [ServiceToolInvocation], stopReason: String? = nil
    ) throws {
        if stopReason == "length", !invs.isEmpty {
            throw ServiceToolResponseExhausted(toolCallCount: invs.count)
        }
        if invs.count == 1 {
            throw invs[0]
        } else if !invs.isEmpty {
            throw ServiceToolInvocations(invocations: invs)
        }
    }

    func respondWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        modelId: String,
        modelName: String
    ) async throws -> String {
        if let trex = resolveTrexBackend(modelId: modelId, modelName: modelName) {
            let events = try await generateTrexEventStream(
                trex,
                messages: messages,
                rawPrompt: nil,
                parameters: parameters,
                stopSequences: stopSequences,
                tools: tools,
                toolChoice: toolChoice,
                modelId: modelId,
                modelName: modelName
            )
            return try await Self.collectToolEventResponse(events.events)
        }
        let augmented = ModelRuntime.applyJSONMode(messages, jsonMode: parameters.jsonMode)
        let events = try await generateEventStream(
            chatBuilder: {
                try ModelRuntime.makeMLXChatMessages(
                    augmented,
                    trace: parameters.ttftTrace,
                    preserveStructuredToolHistory: !tools.isEmpty
                )
            },
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: modelId,
            modelName: modelName
        )
        return try await Self.collectToolEventResponse(events.events)
    }

    nonisolated static func collectToolEventResponse(
        _ events: AsyncThrowingStream<ModelRuntimeEvent, Error>
    ) async throws -> String {
        var accumulated = ""
        var pendingTools: [ServiceToolInvocation] = []
        var terminalStopReason: String?
        // Drain the entire stream so multiple tool invocations parsed by
        // vmlx-swift in a single completion are surfaced together
        // (`BatchEngine.generate` emits one `.toolCall` event per detected
        // call, so iterating to natural EOS captures all of them).
        for try await ev in events {
            switch ev {
            case .inputTokenCount, .cachedInputTokenCount, .reasoningBudget, .logprobs, .completionMetadata:
                break
            case .tokens(let s):
                accumulated += s
            case .reasoning:
                // Non-streaming caller — reasoning is dropped, mirroring
                // the historical `respondWithTools` shape (callers that
                // want reasoning use `streamWithTools`).
                break
            case .prefillProgress:
                break
            case .toolInvocation(let name, let argsJSON):
                pendingTools.append(
                    ServiceToolInvocation(toolName: name, jsonArguments: argsJSON)
                )
            case .toolCallProgress:
                // Non-streaming caller — the incremental envelope preview is a
                // UI-only affordance; only the committed `.toolInvocation`
                // matters here. Dropped, like `.reasoning`/`.prefillProgress`.
                break
            case .completionInfo(_, _, _, let stopReason, _, _):
                terminalStopReason = stopReason
            }
        }
        try Self.throwIfTools(pendingTools, stopReason: terminalStopReason)
        return accumulated
    }

    /// Stream a completion from a raw, pre-formatted prompt — no chat template,
    /// no tools, no reasoning channel. Backs the OpenAI-legacy
    /// `/v1/completions` endpoint (FIM autocomplete), where the prompt must
    /// reach the model verbatim. Yields text and in-band usage hints; callers
    /// must consume accounting before forwarding visible completion text.
    func streamRawText(
        prompt: String,
        parameters: GenerationParameters,
        stopSequences: [String],
        modelId: String,
        modelName: String
    ) async throws -> AsyncThrowingStream<String, Error> {
        let events: ModelRuntimeEventStream
        if let trex = resolveTrexBackend(modelId: modelId, modelName: modelName) {
            events = try await generateTrexEventStream(
                trex,
                messages: [],
                rawPrompt: prompt,
                parameters: parameters,
                stopSequences: stopSequences,
                tools: nil,
                toolChoice: nil,
                modelId: modelId,
                modelName: modelName
            )
        } else {
            events = try await generateEventStream(
                chatBuilder: { [] },
                rawPromptBuilder: { prompt },
                parameters: parameters,
                stopSequences: stopSequences,
                tools: nil,
                toolChoice: nil,
                modelId: modelId,
                modelName: modelName
            )
        }
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let producerTask = Task {
            var cachedInputTokens: Int?
            do {
                for try await ev in events.events {
                    if case .cachedInputTokenCount(let count) = ev {
                        cachedInputTokens = count
                        continue
                    }
                    // Terminal usage must survive cancellation just as it does
                    // in streamWithTools; only generated deltas are suppressed.
                    if case .completionInfo(let count, let rate, let unclosed, let stop, let prefill, let mtp) = ev {
                        continuation.yield(StreamingStatsHint.encode(
                            tokenCount: count, tokensPerSecond: rate, unclosedReasoning: unclosed,
                            stopReason: stop, prefillTokensPerSecond: prefill,
                            cachedInputTokenCount: cachedInputTokens, mtp: mtp
                        ))
                        continue
                    }
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    switch ev {
                    case .inputTokenCount(let count):
                        continuation.yield(StreamingInputTokenHint.encode(count))
                    case .tokens(let text) where !text.isEmpty:
                        continuation.yield(text)
                    case .logprobs(let items) where !items.isEmpty:
                        continuation.yield(StreamingLogprobsHint.encode(items))
                    default:
                        break
                    }
                }
                continuation.finish()
            } catch {
                if Task.isCancelled {
                    continuation.finish()
                } else {
                    continuation.finish(throwing: error)
                }
            }
        }
        continuation.onTermination = { @Sendable _ in
            producerTask.cancel()
        }
        return stream
    }

    func streamWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        modelId: String,
        modelName: String
    ) async throws -> AsyncThrowingStream<String, Error> {
        let events = try await streamResponseEvents(
            messages: messages,
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: modelId,
            modelName: modelName
        )
        return Self.bridgeToolEventStream(
            events.events,
            collectCompleteResponse: parameters.collectCompleteToolResponse
        )
    }

    /// Native typed entry point shared by Responses and the legacy boundary.
    /// Generation, admission and cache-lease ownership stay in one pipeline.
    func streamResponseEvents(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        modelId: String,
        modelName: String
    ) async throws -> ModelRuntimeEventStream {
        if let trex = resolveTrexBackend(modelId: modelId, modelName: modelName) {
            return try await generateTrexEventStream(
                trex,
                messages: messages,
                rawPrompt: nil,
                parameters: parameters,
                stopSequences: stopSequences,
                tools: tools,
                toolChoice: toolChoice,
                modelId: modelId,
                modelName: modelName
            )
        }
        let augmented = ModelRuntime.applyJSONMode(messages, jsonMode: parameters.jsonMode)
        return try await generateEventStream(
            chatBuilder: {
                try ModelRuntime.makeMLXChatMessages(
                    augmented,
                    trace: parameters.ttftTrace,
                    preserveStructuredToolHistory: !tools.isEmpty
                )
            },
            parameters: parameters,
            stopSequences: stopSequences,
            tools: tools,
            toolChoice: toolChoice,
            modelId: modelId,
            modelName: modelName
        )
    }

    // MARK: - TREX Dual-Backend Routing

    private func resolveTrexBackend(
        modelId: String,
        modelName: String
    ) -> (any LocalTextBackend)? {
        guard let trex = LocalRuntimeBackends.trexText,
            LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: modelName
            ) == .trex
        else { return nil }
        return trex
    }

    /// Bounded RAM/GPU allowance for hot routed-expert cache slots when TREX
    /// streams routed MoE experts from SSD (`trexMemory == .ssd`).
    nonisolated static let trexSSDExpertCacheAllowanceBytes: UInt64 = 512 * 1_048_576

    /// Unified engine-aware resident weight byte estimate shared across TREX
    /// memory-safety admission, `projectedLoadFeasibility`, `subagentMemoryProfile`,
    /// and `ChatResidencyHandoff.requiredResidentBytes`.
    ///
    /// - When `resolvedEngine == .trex`:
    ///   - Starts from zero-GPU bundle inspection (`gpuResidentWeightBytes`, which
    ///     already excludes SSD-resident PLE/n-gram tables).
    ///   - If `trexNgramPlacement == .ram`, adds `ssdResidentBytes` because PLE /
    ///     Engram tables are pinned into RAM.
    ///   - If `trexMemory == .ssd` and `routedExpertBytes > 0`, subtracts
    ///     `routedExpertBytes` and adds a bounded hot expert cache allowance
    ///     (`min(routedExpertBytes, 512 MiB)`).
    /// - When `resolvedEngine == .vmlx`: falls back to `effectiveLoadFootprintBytes`.
    nonisolated static func engineAwareResidentWeightBytes(
        modelId: String,
        modelName: String,
        directory: URL,
        rawWeightsBytes: Int64? = nil,
        engine: LocalInferenceEngine? = nil,
        backendSettings: LocalRuntimeBackendSettings? = nil,
        expertOffloadOverride: TrexExpertOffloadOverride? = nil,
        inspectionOverride: LocalBundleInspection? = nil
    ) -> UInt64 {
        let effectiveEngine =
            engine
            ?? LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .text,
                modelId: modelId,
                modelName: modelName
            )
        let resolvedRaw = rawWeightsBytes ?? Self.computeWeightsSizeBytes(at: directory, modelName: modelName)
        guard effectiveEngine == .trex else {
            return UInt64(
                max(
                    0,
                    Self.effectiveLoadFootprintBytes(
                        rawWeightsBytes: resolvedRaw,
                        modelDirectory: directory,
                        modelName: modelName
                    )
                )
            )
        }

        let effectiveBackend = backendSettings ?? LocalRuntimeBackendStore.shared.settings()
        let inspection =
            inspectionOverride
            ?? (try? LocalRuntimeBackends.trexBundleInspector?.inspect(directory: directory))
        if let inspection {
            var resident: UInt64
            if inspection.gpuResidentWeightBytes > 0 {
                resident = inspection.gpuResidentWeightBytes
            } else if inspection.totalWeightBytes > inspection.ssdResidentBytes {
                resident = inspection.totalWeightBytes - inspection.ssdResidentBytes
            } else {
                resident = UInt64(max(0, resolvedRaw))
            }
            if effectiveBackend.trexNgramPlacement == .ram, inspection.ssdResidentBytes > 0 {
                let (sum, overflow) = resident.addingReportingOverflow(inspection.ssdResidentBytes)
                resident = overflow ? UInt64.max : sum
            }
            let resolvedOffload = effectiveBackend.resolvedExpertOffload(
                agentOverride: expertOffloadOverride
            )
            let shouldOffloadExperts =
                inspection.supportsExpertOffload
                && inspection.routedExpertBytes > 0
                && (resolvedOffload.mode == .on
                    || (resolvedOffload.mode == .auto && effectiveBackend.trexMemory == .ssd))
            if shouldOffloadExperts {
                let pct = Double(min(max(resolvedOffload.offloadPercent ?? 100, 0), 100)) / 100.0
                let offloadedBytes = UInt64(
                    (Double(min(resident, inspection.routedExpertBytes)) * pct).rounded(.down)
                )
                let allowance: UInt64 =
                    pct > 0
                    ? max(
                        inspection.expertStagingBytes,
                        min(offloadedBytes, Self.trexSSDExpertCacheAllowanceBytes)
                    )
                    : 0
                resident = (resident - min(resident, offloadedBytes)) &+ allowance
            }
            return resident
        }

        return UInt64(
            max(
                0,
                Self.effectiveLoadFootprintBytes(
                    rawWeightsBytes: resolvedRaw,
                    modelDirectory: directory,
                    modelName: modelName
                )
            )
        )
    }

    /// Calibrated TREX working-set estimate. Unlike MLX's dynamic graph allocator
    /// (+25% inflation), TREX uses exact-size Metal buffers / mmap weight views
    /// with bounded activation & KV scratch (~8% of resident weights, clamped to
    /// `[512 MiB, 2 GiB]`), so 9.5–10 GB models on 16 GB Macs and 100 GB
    /// SSD-streamed MoE bundles are not falsely over-blocked.
    nonisolated static func estimatedTrexWorkingSetBytes(
        residentWeightBytes: UInt64,
        physicalMemoryBytes: UInt64
    ) -> UInt64? {
        guard physicalMemoryBytes > 0, residentWeightBytes > 0 else { return nil }
        let minOverhead: UInt64 = 512 * 1_048_576
        let maxOverhead: UInt64 = 2 * 1_073_741_824
        let proportional = UInt64((Double(residentWeightBytes) * 0.08).rounded(.up))
        let overhead = min(maxOverhead, max(minOverhead, proportional))
        let (total, overflow) = residentWeightBytes.addingReportingOverflow(overhead)
        return overflow ? nil : total
    }

    /// Enforces unified cross-engine residency conflicts (vMLX + TREX in-flight
    /// loads and vMLX + TREX residents) before a TREX load. Returns `true` if any
    /// conflict caused a suspension so the caller's retry loop re-checks state.
    private func enforceStrictSingleModelBeforeTrexLoad(
        incomingName: String,
        policy: ModelEvictionPolicy,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken?,
        parentRetention: ParentResidencyRetention?,
        afterColdLoadWait: Bool
    ) async throws -> Bool {
        if let otherVMLXLoading = loadingTasks.first(where: { $0.key != incomingName }) {
            if parentRetention != nil {
                throw ResidencyRefusedError(
                    requestedModel: incomingName,
                    conflict: .wouldCancelLoadInFlight(otherVMLXLoading.key)
                )
            }
            let suffix = afterColdLoadWait ? " after cold-load wait" : ""
            if policy == .strictSingleModel, intent != .handoffRestore {
                try refuseBackgroundLoadIfItWouldDisturb(
                    intent: intent,
                    requested: incomingName,
                    conflict: .wouldCancelLoadInFlight(otherVMLXLoading.key)
                )
                genLog.info(
                    "trexLoad: strict drain of in-flight vMLX load \(otherVMLXLoading.key, privacy: .public)\(suffix, privacy: .public)"
                )
                await cancelAndDrainLoadingTasks([(otherVMLXLoading.key, otherVMLXLoading.value)])
            } else {
                if policy == .strictSingleModel {
                    guard let restoreOwnershipToken,
                        otherVMLXLoading.value.childOwnershipToken == restoreOwnershipToken
                    else {
                        throw HandoffRestoreBlockedError(
                            requestedModel: incomingName,
                            protectedResident: otherVMLXLoading.key
                        )
                    }
                    genLog.info(
                        "trexLoad: handoff restore waiting for in-flight vMLX load \(otherVMLXLoading.key, privacy: .public)\(suffix, privacy: .public)"
                    )
                }
                await awaitConflictingLoadWithoutCancellation(
                    name: otherVMLXLoading.key,
                    record: otherVMLXLoading.value
                )
            }
            return true
        }

        if let otherTrexLoading = trexLoadingTasks.first(where: { $0.key != incomingName }) {
            if parentRetention != nil {
                throw ResidencyRefusedError(
                    requestedModel: incomingName,
                    conflict: .wouldCancelLoadInFlight(otherTrexLoading.key)
                )
            }
            try await resolveConflictingTrexLoad(
                requestedName: incomingName,
                otherName: otherTrexLoading.key,
                otherRecord: otherTrexLoading.value,
                policy: policy,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken,
                afterColdLoadWait: afterColdLoadWait
            )
            return true
        }

        guard parentRetention == nil && policy == .strictSingleModel else {
            return false
        }

        if let otherVMLX = modelCache.keys.first(where: { $0 != incomingName }) {
            try await evictOtherResidentForStrictSingleModel(
                requestedName: incomingName,
                otherName: otherVMLX,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken
            )
            return true
        }

        let otherTrex: String?
        if let cached = trexResidentModels.first(where: { $0 != incomingName }) {
            otherTrex = cached
        } else if let trex = LocalRuntimeBackends.trexText {
            otherTrex = await trex.residentModelNames().first(where: { $0 != incomingName })
        } else {
            otherTrex = nil
        }
        if let otherTrex {
            try await evictOtherResidentForStrictSingleModel(
                requestedName: incomingName,
                otherName: otherTrex,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken
            )
            return true
        }

        return false
    }

    private nonisolated static func resolvedTrexMaxBatchSize(
        runtimeSettings: VMLXServerRuntimeSettings
    ) -> Int {
        #if canImport(TrexLM)
            return TrexTextBackend.resolvedMaxBatchSize(runtimeSettings: runtimeSettings)
        #else
            return ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(for: runtimeSettings)
        #endif
    }

    /// Evaluates Osaurus's Memory Safety load budget for a TREX bundle using
    /// `engineAwareResidentWeightBytes` (accounting for `trexMemory == .ssd`
    /// routed-expert streaming and `trexNgramPlacement == .ram`) and TREX's
    /// calibrated working-set estimate.
    nonisolated static func evaluateTrexMemorySafetyAdmission(
        modelName: String,
        directory: URL,
        runtimeSettings: VMLXServerRuntimeSettings,
        backendSettings: LocalRuntimeBackendSettings? = nil,
        expertOffloadOverride: TrexExpertOffloadOverride? = nil,
        inspectionOverride: LocalBundleInspection? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        host: MemoryStatus? = nil
    ) -> (decision: MemorySafetyLoadDecision, refusal: MemorySafetyLoadRefusal?) {
        let gpuWeightBytes = Self.engineAwareResidentWeightBytes(
            modelId: modelName,
            modelName: modelName,
            directory: directory,
            engine: .trex,
            backendSettings: backendSettings,
            expertOffloadOverride: expertOffloadOverride,
            inspectionOverride: inspectionOverride
        )
        let estimatedWorkingSetBytes = Self.estimatedTrexWorkingSetBytes(
            residentWeightBytes: gpuWeightBytes,
            physicalMemoryBytes: physicalMemoryBytes
        )
        let admissionPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: runtimeSettings,
            baseLoadConfiguration: .osaurusProduction,
            bundleFacts: nil,
            host: host ?? MemoryStatus.snapshot(),
            request: VMLXMemoryRequestEstimate(workingSetBytes: estimatedWorkingSetBytes)
        )
        let blockingIssueMessages = admissionPlan.blockingIssues.map { issue in
            if issue.field == "memorySafety.requestEstimate" {
                return
                    "\(issue.field): \(Self.memorySafetyRequestEstimateMessage(estimatedWorkingSetBytes: estimatedWorkingSetBytes, resolvedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes))"
            }
            return "\(issue.field): \(issue.message)"
        }
        let decision = MemorySafetyLoadDecision(
            modelName: modelName,
            estimatedWorkingSetBytes: estimatedWorkingSetBytes,
            resolvedLoadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
            allowed: blockingIssueMessages.isEmpty,
            displaySummary: admissionPlan.displaySummary,
            useMmapSafetensors: admissionPlan.loadConfiguration.useMmapSafetensors,
            blockingIssues: blockingIssueMessages,
            timestamp: Date()
        )
        let refusal: MemorySafetyLoadRefusal? =
            blockingIssueMessages.isEmpty
            ? nil
            : MemorySafetyLoadRefusal(
                modelName: modelName,
                estimatedWorkingSetBytes: estimatedWorkingSetBytes,
                loadBudgetBytes: admissionPlan.resolvedLoadBudgetBytes,
                issues: blockingIssueMessages
            )
        return (decision, refusal)
    }

    private func admitTrexModelLoad(
        modelId: String,
        modelName: String,
        directory: URL,
        runtimeSettings: VMLXServerRuntimeSettings,
        backendSettings: LocalRuntimeBackendSettings,
        expertOffloadOverride: TrexExpertOffloadOverride? = nil
    ) throws -> Int64 {
        let (decision, refusal) = Self.evaluateTrexMemorySafetyAdmission(
            modelName: modelName,
            directory: directory,
            runtimeSettings: runtimeSettings,
            backendSettings: backendSettings,
            expertOffloadOverride: expertOffloadOverride
        )
        lastMemorySafetyLoadDecision = decision
        let loadFootprintBytes = Int64(
            clamping: Self.engineAwareResidentWeightBytes(
                modelId: modelId,
                modelName: modelName,
                directory: directory,
                engine: .trex,
                backendSettings: backendSettings,
                expertOffloadOverride: expertOffloadOverride
            )
        )
        let rawWeightsBytes = max(
            loadFootprintBytes,
            Self.computeWeightsSizeBytes(at: directory, modelName: modelName)
        )
        if loadFootprintBytes > 0 {
            try checkRAMFeasibility(
                modelName: modelName,
                incomingWeightsBytes: rawWeightsBytes,
                incomingLoadFootprintBytes: loadFootprintBytes,
                excludingResident: modelName,
                modelDirectory: directory,
                refuseOnShortfall: false,
                automaticMemoryLimitsDisabled: ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(
                    for: runtimeSettings
                )
            )
        }
        if let refusal {
            let issueSummary = refusal.issues.joined(separator: "; ")
            genLog.error(
                "trexLoad: memory safety refused \(modelName, privacy: .public): \(issueSummary, privacy: .public)"
            )
            throw refusal
        }
        return loadFootprintBytes
    }

    private func resolveLocalDirectoryForTrex(modelId: String, modelName: String) throws -> URL {
        let resolved: URL
        if let installed = ModelManager.findInstalledMLXModel(named: modelId)
            ?? ModelManager.findInstalledMLXModel(named: modelName)
        {
            resolved = installed.localDirectory
        } else if let dir = Self.findLocalDirectory(forModelId: modelId)
            ?? Self.findLocalDirectory(forModelId: modelName)
        {
            resolved = dir
        } else {
            throw NSError(
                domain: "ModelRuntime",
                code: 22,
                userInfo: [NSLocalizedDescriptionKey: "Local model directory not found for \(modelId)"]
            )
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
            try ModelManifest.validateLoad(at: resolved)
        }
        return resolved
    }

    private nonisolated static func isTrexDiskDirectoryUsable(_ baseDir: URL) -> Bool {
        #if canImport(TrexLM)
            return TrexTextBackend.isDiskCacheDirectoryUsable(baseDir)
        #else
            let path = baseDir.standardizedFileURL.path
            if path == "/dev/null" || path.hasPrefix("/dev/null/") { return false }
            return diskCacheProbeFailure(baseDir) == nil
        #endif
    }

    private func buildLocalPrefixCachePlan(
        runtimeSettings: VMLXServerRuntimeSettings,
        keepCacheInRAM: Bool?
    ) -> LocalPrefixCachePlan {
        let effective = Self.effectiveCache(runtimeSettings.cache, keepCacheInRAM: keepCacheInRAM)
        guard effective.prefix.enabled else { return .off }
        let baseDir = Self.diskCacheDirectoryForDisplay(for: effective)
        let trexDir = baseDir.appendingPathComponent("trex_prefix", isDirectory: true)
        let diskRequested = effective.blockDisk.enabled
        let diskUsable = diskRequested && Self.isTrexDiskDirectoryUsable(baseDir)
        let diskCap = Self.diskCacheCap(for: effective, directory: baseDir)
        let ssdBudget = UInt64(max(0, diskCap.capBytes))
        let effectiveRuntime = Self.effectiveCacheSettings(
            inheriting: runtimeSettings,
            keepCacheInRAM: keepCacheInRAM
        )
        let ramBytes = UInt64(
            max(
                0,
                Self.keepCacheInRAMResidentByteBudget(
                    for: effectiveRuntime,
                    explicitMemoryLimitMB: effective.prefix.memoryLimitMB
                )
            )
        )
        let ramBudget: UInt64? = ramBytes > 0 ? ramBytes : nil
        if effective.pagedKV.enabled && diskUsable {
            return .tiered(ramBudgetBytes: ramBudget, ssdDirectory: trexDir, ssdBudgetBytes: ssdBudget)
        } else if effective.pagedKV.enabled {
            return .ram(budgetBytes: ramBudget)
        } else if diskUsable {
            return .ssd(directory: trexDir, budgetBytes: ssdBudget)
        } else if diskRequested {
            return .ram(budgetBytes: ramBudget)
        }
        return .off
    }

    /// Unified TREX load / warm-reuse gate shared by `preloadOnTrex`,
    /// `generateTrexEventStream`, and cold `probeNextToken`/`probeChoice`.
    /// Serializes cold loads via `coldLoadSlot`, enforces cross-engine
    /// `strictSingleModel` / `manualMultiModel` / `ParentResidencyRetentionContext` /
    /// `.handoffRestore` invariants, reserves `inflightLoadWeights`, tracks
    /// `SwapPressureMonitor`, and never stamps `restoreOwnershipToken` onto a
    /// restored parent's `childOwnershipToken`.
    private func ensureTrexLoadedForRuntime(
        _ trex: any LocalTextBackend,
        modelId: String,
        modelName: String,
        directory: URL,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken?,
        keepCacheInRAM: Bool?,
        expertOffload: TrexExpertOffloadOverride? = nil,
        auxiliaryCacheIntent: Bool,
        suppressProgressUI: Bool,
        sessionId: String?
    ) async throws -> (wasColdLoad: Bool, loadedInfo: LocalLoadedModelInfo?) {
        try Task.checkCancellation()
        let parentRetention = ParentResidencyRetentionContext.current
        let callerOwnershipToken = ModelResidencyOwnershipContext.childOwnershipToken
        let policy = await ServerConfigurationStore.load()?.modelEvictionPolicy ?? .strictSingleModel

        let allowCacheReconfigure =
            !auxiliaryCacheIntent
            && keepCacheInRAM != nil
            && Self.shouldReconfigureResidentCache(intent: intent, keepCacheInRAM: keepCacheInRAM)
        let allowExpertOffloadReconfigure =
            !auxiliaryCacheIntent
            && !(intent == .background && expertOffload == nil)

        func canReuseResidentWithoutLoad() -> Bool {
            guard trexResidentModels.contains(modelName) else { return false }
            if allowCacheReconfigure && trexKeepCacheInRAMOverride[modelName] != keepCacheInRAM {
                return false
            }
            if allowExpertOffloadReconfigure && trexExpertOffloadOverride[modelName] != expertOffload {
                return false
            }
            return true
        }

        // Loop 1: check warm reuse, coalesce in-flight loads, and resolve
        // cross-engine conflicts before acquiring `coldLoadSlot`.
        while true {
            try Task.checkCancellation()
            try validateParentRetention(parentRetention, target: modelName)
            if canReuseResidentWithoutLoad() {
                return (wasColdLoad: false, loadedInfo: nil)
            }

            if let existingRecord = trexLoadingTasks[modelName] {
                do {
                    let info = try await existingRecord.task.value
                    try validateParentRetention(parentRetention, target: modelName)
                    return (wasColdLoad: false, loadedInfo: info)
                } catch is CancellationError {
                    if trexLoadingTasks[modelName]?.id == existingRecord.id {
                        trexLoadingTasks.removeValue(forKey: modelName)
                    }
                    trexLoadingModels.remove(modelName)
                    continue
                } catch {
                    if trexLoadingTasks[modelName]?.id == existingRecord.id {
                        trexLoadingTasks.removeValue(forKey: modelName)
                    }
                    trexLoadingModels.remove(modelName)
                    throw error
                }
            }

            let resolvedConflict = try await enforceStrictSingleModelBeforeTrexLoad(
                incomingName: modelName,
                policy: policy,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken,
                parentRetention: parentRetention,
                afterColdLoadWait: false
            )
            if resolvedConflict { continue }
            break
        }

        try await acquireColdLoadSlot()
        defer { releaseColdLoadSlot() }

        // Loop 2: re-check after `acquireColdLoadSlot()` because the actor is
        // reentrant across suspension.
        while true {
            try Task.checkCancellation()
            try validateParentRetention(parentRetention, target: modelName)
            if canReuseResidentWithoutLoad() {
                return (wasColdLoad: false, loadedInfo: nil)
            }

            if let existingRecord = trexLoadingTasks[modelName] {
                do {
                    let info = try await existingRecord.task.value
                    try validateParentRetention(parentRetention, target: modelName)
                    return (wasColdLoad: false, loadedInfo: info)
                } catch is CancellationError {
                    if trexLoadingTasks[modelName]?.id == existingRecord.id {
                        trexLoadingTasks.removeValue(forKey: modelName)
                    }
                    trexLoadingModels.remove(modelName)
                    continue
                } catch {
                    if trexLoadingTasks[modelName]?.id == existingRecord.id {
                        trexLoadingTasks.removeValue(forKey: modelName)
                    }
                    trexLoadingModels.remove(modelName)
                    throw error
                }
            }

            let resolvedConflict = try await enforceStrictSingleModelBeforeTrexLoad(
                incomingName: modelName,
                policy: policy,
                intent: intent,
                restoreOwnershipToken: restoreOwnershipToken,
                parentRetention: parentRetention,
                afterColdLoadWait: true
            )
            if resolvedConflict { continue }
            break
        }

        try Task.checkCancellation()
        try validateParentRetention(parentRetention, target: modelName)

        let runtimeSettings = ServerRuntimeSettingsStore.snapshot()
        let backendSettings = LocalRuntimeBackendStore.shared.settings()
        let isColdLoad = !trexResidentModels.contains(modelName)
        if isColdLoad {
            SwapPressureMonitor.shared.beginResidencyEpisode(model: modelName)
        }

        let effectiveExpertOffload =
            (!isColdLoad && !allowExpertOffloadReconfigure)
            ? trexExpertOffloadOverride[modelName]
            : expertOffload

        let loadFootprintBytes: Int64
        do {
            loadFootprintBytes = try admitTrexModelLoad(
                modelId: modelId,
                modelName: modelName,
                directory: directory,
                runtimeSettings: runtimeSettings,
                backendSettings: backendSettings,
                expertOffloadOverride: effectiveExpertOffload
            )
        } catch {
            if isColdLoad {
                SwapPressureMonitor.shared.endEpisodeOnLoadFailure(
                    model: modelName,
                    residentCount: allResidentModelNames.count
                )
            }
            throw error
        }

        inflightLoadWeights[modelName] = loadFootprintBytes
        defer { inflightLoadWeights.removeValue(forKey: modelName) }

        if policy == .manualMultiModel, isColdLoad {
            do {
                try await unloadForFlexibleResidentBudget(
                    targetName: modelName,
                    incomingWeightsSizeBytes: loadFootprintBytes,
                    intent: parentRetention == nil ? intent : .background,
                    restoreOwnershipToken: restoreOwnershipToken
                )
            } catch {
                SwapPressureMonitor.shared.endEpisodeOnLoadFailure(
                    model: modelName,
                    residentCount: allResidentModelNames.count
                )
                throw error
            }
        }

        try Task.checkCancellation()
        try validateParentRetention(parentRetention, target: modelName)

        let effectiveKeepCache =
            (!isColdLoad && !allowCacheReconfigure)
            ? trexKeepCacheInRAMOverride[modelName]
            : keepCacheInRAM
        let maxBatch = Self.resolvedTrexMaxBatchSize(runtimeSettings: runtimeSettings)
        let loadRequest = LocalModelLoadRequest(
            modelId: modelId,
            modelName: modelName,
            directory: directory,
            prefixCache: buildLocalPrefixCachePlan(
                runtimeSettings: runtimeSettings,
                keepCacheInRAM: effectiveKeepCache
            ),
            maxBatchSize: maxBatch,
            speculationEnabled: nil,
            interactive: intent == .interactive,
            suppressProgressUI: suppressProgressUI || intent == .background,
            loadSignature: backendSettings.trexWeightLoadSignature,
            keepCacheInRAMOverride: effectiveKeepCache,
            expertOffloadOverride: effectiveExpertOffload,
            allowCacheReconfigure: allowCacheReconfigure
        )

        let reportLoadUI = isColdLoad && !suppressProgressUI && intent != .background
        let reportWarmupUI = isColdLoad && !reportLoadUI
        if reportLoadUI {
            InferenceProgressManager.shared.modelLoadWillStartAsync(
                sessionID: sessionId,
                reloadCause: unloadCauses[modelName]
            )
        } else if reportWarmupUI {
            WarmupProgressHub.shared.modelLoadWillStart(model: modelName)
        }
        defer {
            if reportLoadUI {
                InferenceProgressManager.shared.modelLoadDidFinishAsync(sessionID: sessionId)
            } else if reportWarmupUI {
                WarmupProgressHub.shared.finish(model: modelName)
            }
        }

        let loadID = allocateLoadingTaskID()
        let loadTask = Task<LocalLoadedModelInfo, Error> {
            try await trex.load(loadRequest, onProgress: nil)
        }
        trexLoadingTasks[modelName] = TrexLoadingTaskRecord(
            id: loadID,
            task: loadTask,
            childOwnershipToken: callerOwnershipToken,
            parentRetention: parentRetention
        )
        trexLoadingModels.insert(modelName)

        do {
            let loadedInfo = try await withTaskCancellationHandler {
                try await loadTask.value
            } onCancel: {
                loadTask.cancel()
            }
            if trexLoadingTasks[modelName]?.id == loadID {
                trexLoadingTasks.removeValue(forKey: modelName)
            }
            trexLoadingModels.remove(modelName)

            trexResidentModels.insert(modelName)
            if loadedInfo.residentWeightBytes > 0 {
                trexResidentWeights[modelName] = Int64(clamping: loadedInfo.residentWeightBytes)
            } else if loadFootprintBytes > 0, trexResidentWeights[modelName] == nil {
                trexResidentWeights[modelName] = loadFootprintBytes
            }
            if let effectiveKeepCache {
                trexKeepCacheInRAMOverride[modelName] = effectiveKeepCache
            } else if isColdLoad || allowCacheReconfigure {
                trexKeepCacheInRAMOverride.removeValue(forKey: modelName)
            }
            if let effectiveExpertOffload {
                trexExpertOffloadOverride[modelName] = effectiveExpertOffload
            } else if isColdLoad || allowExpertOffloadReconfigure {
                trexExpertOffloadOverride.removeValue(forKey: modelName)
            }
            unloadCauses.removeValue(forKey: modelName)
            chatCloseReleases.remove(modelName)
            // P0-1: `childOwnershipToken` comes strictly from the task's
            // `ModelResidencyOwnershipContext.childOwnershipToken`, NEVER from
            // `restoreOwnershipToken` (which is only the `.handoffRestore`
            // child-eviction permit).
            if isColdLoad || residentMetadata[modelName] == nil {
                residentMetadata[modelName] = ResidentMetadata(
                    identity: ModelResidencyIdentity(modelName: modelName, generation: UUID()),
                    childOwnershipToken: callerOwnershipToken
                )
            }
            if isColdLoad {
                SwapPressureMonitor.shared.markLoadCompleted(model: modelName)
            }
            currentModelName = modelName
            if isColdLoad {
                publishResidencyChange(reason: .load)
            }
            try validateParentRetention(parentRetention, target: modelName)
            return (wasColdLoad: isColdLoad, loadedInfo: loadedInfo)
        } catch {
            if trexLoadingTasks[modelName]?.id == loadID {
                trexLoadingTasks.removeValue(forKey: modelName)
            }
            trexLoadingModels.remove(modelName)
            // Reconcile with live TREX residents so a model committed right as
            // cancellation arrived is never orphaned.
            let liveTrexResidents = Set(await trex.residentModelNames())
            if liveTrexResidents.contains(modelName) {
                if !trexResidentModels.contains(modelName) {
                    trexResidentModels.insert(modelName)
                    if residentMetadata[modelName] == nil {
                        residentMetadata[modelName] = ResidentMetadata(
                            identity: ModelResidencyIdentity(modelName: modelName, generation: UUID()),
                            childOwnershipToken: callerOwnershipToken
                        )
                    }
                    publishResidencyChange(reason: .load)
                }
                if error is CancellationError, isColdLoad, await ModelLease.shared.count(for: modelName) == 0 {
                    _ = await unload(name: modelName, reason: .explicit)
                }
            } else if isColdLoad {
                SwapPressureMonitor.shared.endEpisodeOnLoadFailure(
                    model: modelName,
                    residentCount: allResidentModelNames.count
                )
            }
            throw error
        }
    }

    private func preloadOnTrex(
        _ trex: any LocalTextBackend,
        modelId: String,
        modelName: String,
        intent: ModelLoadIntent,
        restoreOwnershipToken: ModelResidencyOwnershipToken? = nil,
        source: RequestSource?,
        keepCacheInRAM: Bool?,
        expertOffload: TrexExpertOffloadOverride? = nil
    ) async throws {
        let directory = try resolveLocalDirectoryForTrex(modelId: modelId, modelName: modelName)
        _ = try await ensureTrexLoadedForRuntime(
            trex,
            modelId: modelId,
            modelName: modelName,
            directory: directory,
            intent: intent,
            restoreOwnershipToken: restoreOwnershipToken,
            keepCacheInRAM: keepCacheInRAM,
            expertOffload: expertOffload,
            auxiliaryCacheIntent: false,
            suppressProgressUI: intent == .background,
            sessionId: nil
        )
        if let source,
            trexResidentModels.contains(modelName),
            residentMetadata[modelName]?.childOwnershipToken == ModelResidencyOwnershipContext.childOwnershipToken,
            lastUseSource[modelName] == nil
        {
            lastUseSource[modelName] = source
        }
        if await ModelLease.shared.count(for: modelName) == 0 {
            await scheduleIdleResidency(for: modelName)
        }
    }

    /// Resolves TREX sampling parameters by merging `runtimeSettings.generation`
    /// defaults under explicit per-request overrides, leaving unset fields `nil`
    /// so TREX preserves bundle defaults (`generation_config.json` / `jang_config.json`).
    nonisolated static func resolveTrexSampling(
        parameters: GenerationParameters,
        runtimeDefaults: VMLXServerGenerationDefaults
    ) -> LocalResolvedSampling {
        let reqTemp: Float? = parameters.samplingParametersAreImplicit ? nil : parameters.temperature
        let resolvedTemp: Float? = reqTemp ?? runtimeDefaults.temperature.map(Float.init)
        let resolvedMaxTokens: Int? =
            parameters.maxTokensExplicit ? parameters.maxTokens : runtimeDefaults.maxTokens
        let reqTopP: Float? = parameters.samplingParametersAreImplicit ? nil : parameters.topPOverride
        let resolvedTopP: Float? = reqTopP ?? runtimeDefaults.topP.map(Float.init)
        let resolvedTopK: Int? = parameters.topKOverride ?? runtimeDefaults.topK
        let resolvedMinP: Float? = parameters.minPOverride ?? runtimeDefaults.minP.map(Float.init)
        let resolvedRepPenalty: Float? =
            parameters.repetitionPenalty ?? runtimeDefaults.repetitionPenalty.map(Float.init)
        return LocalResolvedSampling(
            temperature: resolvedTemp,
            maxTokens: resolvedMaxTokens,
            topP: resolvedTopP,
            topK: resolvedTopK,
            minP: resolvedMinP,
            repetitionPenalty: resolvedRepPenalty,
            presencePenalty: parameters.presencePenalty,
            frequencyPenalty: parameters.frequencyPenalty,
            seed: parameters.seed
        )
    }

    /// Builds sanitized template context and hoisted thinking/effort flags for TREX,
    /// forwarding `preserveThinking` and stripping `enable_thinking`/`reasoning_effort`
    /// from `templateContext` so they never double-apply.
    nonisolated static func resolveTrexTemplateAndThinking(
        parameters: GenerationParameters,
        toolChoice: ToolChoiceOption?
    ) -> (templateContext: [String: JSONValue], thinking: Bool?, reasoningEffort: String?) {
        var templateContext: [String: JSONValue] = parameters.templateKwargs ?? [:]
        if let toolChoice {
            switch toolChoice {
            case .none:
                templateContext["tool_choice"] = .string("none")
            case .auto:
                templateContext["tool_choice"] = .string("auto")
            case .required:
                templateContext["tool_choice"] = .string("required")
            case .function(let target):
                templateContext["tool_choice"] = .string("required")
                templateContext["tool_choice_name"] = .string(target.function.name)
            }
        }
        if let preserveThinking = parameters.modelOptions["preserveThinking"]?.boolValue {
            templateContext["preserve_thinking"] = .bool(preserveThinking)
        }
        let templateThinking: Bool? = {
            if case .bool(let b)? = templateContext.removeValue(forKey: "enable_thinking") {
                return b
            }
            return nil
        }()
        let templateEffort: String? = {
            if case .string(let s)? = templateContext.removeValue(forKey: "reasoning_effort") {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }()
        let explicitThinking: Bool? =
            parameters.modelOptions["disableThinking"]?.boolValue.map { !$0 }
            ?? templateThinking
        let explicitEffort: String? = {
            if let opt = parameters.modelOptions["reasoningEffort"]?.stringValue {
                let trimmed = opt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    // When the Osaurus UI/request explicitly disables thinking
                    // (`disableThinking == true`) without an explicit template
                    // `reasoning_effort`, ignore any stale persisted non-off
                    // `reasoningEffort` so dual-control templates like Qwen4
                    // never fail on `enable_thinking=false` + `reasoning_effort=high`.
                    if parameters.modelOptions["disableThinking"]?.boolValue == true,
                        templateEffort == nil,
                        !DeclaredReasoningEffort.isOffEffort(trimmed)
                    {
                        return nil
                    }
                    return trimmed
                }
            }
            return templateEffort
        }()
        return (templateContext, explicitThinking, explicitEffort)
    }

    private func generateTrexEventStream(
        _ trex: any LocalTextBackend,
        messages: [ChatMessage],
        rawPrompt: String?,
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool]?,
        toolChoice: ToolChoiceOption?,
        modelId: String,
        modelName: String
    ) async throws -> ModelRuntimeEventStream {
        try Task.checkCancellation()
        let parentRetention = ParentResidencyRetentionContext.current
        let callerOwnershipToken = ModelResidencyOwnershipContext.childOwnershipToken

        // Compute native response_format before message preparation so TREX does
        // not mutate the system prompt (busting the prefix cache) when native
        // grammar-constrained JSON mode is already active.
        let responseFormatJSON: String?
        if let jsonSchema = parameters.jsonSchema, !jsonSchema.isEmpty {
            responseFormatJSON = #"{"type":"json_schema","json_schema":{"name":"response","schema":\#(jsonSchema),"strict":true}}"#
        } else if parameters.jsonMode {
            responseFormatJSON = #"{"type":"json_object"}"#
        } else {
            responseFormatJSON = nil
        }

        // Validate and convert media/messages before touching residency or loading weights.
        // Preserve structured tool history even on follow-up turns where `tools` is empty.
        let augmentedMessages =
            responseFormatJSON != nil
            ? messages
            : Self.applyJSONMode(messages, jsonMode: parameters.jsonMode)
        let localMessages = try Self.makeLocalChatMessages(
            augmentedMessages,
            preserveStructuredToolHistory: true
        )

        let deletionAccess = try await beginModelDeletionProtectedAccess(
            modelID: modelId,
            modelName: modelName
        )
        defer { finishModelDeletionProtectedAccess(deletionAccess) }

        let wasResident = trexResidentModels.contains(modelName)
        let activityID = parameters.activityID
        await InferenceActivityRegistry.shared.begin(
            id: activityID,
            modelName: modelName,
            source: parameters.activitySource,
            sessionID: parameters.sessionId,
            phase: wasResident ? .queued : .loading
        )

        let conversationHold = registerConversationGeneration(modelName: modelName)
        genLog.info(
            "generateTrexEventStream: start model=\(modelName, privacy: .public) conversationHold=\(conversationHold.map { String($0.id.uuidString.prefix(8)) } ?? "none", privacy: .public)"
        )

        // Per-request contextLengthCap: combine admissionPositionLimit with Chat UI's
        // configured cap ONLY on `.chatUI` requests (never leaking into HTTP API or
        // triggering weight reloads).
        let chatContextCap: Int?
        if parameters.requestSource == .chatUI {
            chatContextCap = await MainActor.run { ChatConfigurationStore.load().contextLengthCap }
                .flatMap { $0 > 0 ? $0 : nil }
        } else {
            chatContextCap = nil
        }
        let resolvedContextLengthCap: Int? = {
            switch (parameters.admissionPositionLimit, chatContextCap) {
            case (let a?, let c?): return min(a, c)
            case (let a?, nil): return a
            case (nil, let c?): return c
            case (nil, nil): return nil
            }
        }()

        do {
            let directory = try resolveLocalDirectoryForTrex(modelId: modelId, modelName: modelName)

            // TREX enforces `tool_choice` natively against the full tools list,
            // preserving the tool-schema prefix for prefix-cache reuse even when
            // `toolChoice == .function(name)`.
            let localTools: [[String: JSONValue]]? = Self.makeTrexTools(
                tools: tools,
                toolChoice: toolChoice
            )

            let templateResolved = Self.resolveTrexTemplateAndThinking(
                parameters: parameters,
                toolChoice: toolChoice
            )

            let cacheIntent: LocalCachePromptIntent
            if parameters.warmupPrefill {
                cacheIntent = .reusablePrefixWarmup
            } else if parameters.auxiliaryCacheIntent {
                cacheIntent = .auxiliary
            } else {
                cacheIntent = .generation
            }

            let filteredStopSequences = stopSequences.filter { !$0.isEmpty }

            // Wrap load + stream creation in a cancellable task wired into
            // `InferenceActivityRegistry` BEFORE awaiting load so LiveActivity
            // Cancel aborts cold loads immediately during `.loading`.
            let loadAndSubmitTask = Task<(wasColdLoad: Bool, upstream: ModelRuntimeEventStream), Error> {
                let loadOutcome = try await self.ensureTrexLoadedForRuntime(
                    trex,
                    modelId: modelId,
                    modelName: modelName,
                    directory: directory,
                    intent: parameters.loadIntent,
                    restoreOwnershipToken: nil,
                    keepCacheInRAM: parameters.keepCacheInRAM,
                    expertOffload: parameters.expertOffload,
                    auxiliaryCacheIntent: parameters.auxiliaryCacheIntent,
                    suppressProgressUI: parameters.suppressProgressUI,
                    sessionId: parameters.sessionId
                )

                // Validate parentRetention before mutating residency metadata
                // or submitting to TREX so an expired permit never mutates state
                // or leaks an undrained producer/lease.
                try self.validateParentRetention(parentRetention, target: modelName)

                // Defer residency-active mutations until after admission and
                // load succeed so a refused request never mutates another
                // surface's idle timer, owner token, or `lastUseSource`.
                await self.markModelActiveForResidency(modelName)
                if !loadOutcome.wasColdLoad,
                    let key = self.residentKey(matching: modelName),
                    var metadata = self.residentMetadata[key],
                    let owner = metadata.childOwnershipToken,
                    owner != callerOwnershipToken
                {
                    // Another surface reused a child-owned resident: mark shared
                    // rather than stealing ownership onto the incoming caller.
                    metadata.childOwnershipToken = nil
                    self.residentMetadata[key] = metadata
                }
                self.lastUseSource[modelName] = Self.resolvedResidencySource(
                    existing: self.lastUseSource[modelName],
                    incoming: parameters.requestSource,
                    preserveExisting: parameters.preserveExistingResidencyOwner
                )
                if ChatExecutionContext.isVoiceCall {
                    self.voiceCallTurnAt[modelName] = Date()
                }

                let runtimeSettings = ServerRuntimeSettingsStore.snapshot()
                let backendSettings = LocalRuntimeBackendStore.shared.settings()
                let maxBatch = Self.resolvedTrexMaxBatchSize(runtimeSettings: runtimeSettings)
                let sampling = Self.resolveTrexSampling(
                    parameters: parameters,
                    runtimeDefaults: runtimeSettings.generation
                )
                let effectiveKeepCache =
                    (parameters.auxiliaryCacheIntent
                        || parameters.keepCacheInRAM == nil
                        || !Self.shouldReconfigureResidentCache(
                            intent: parameters.loadIntent,
                            keepCacheInRAM: parameters.keepCacheInRAM
                        ))
                    ? self.trexKeepCacheInRAMOverride[modelName]
                    : parameters.keepCacheInRAM
                let effectiveExpertOffload =
                    (parameters.auxiliaryCacheIntent
                        || (parameters.loadIntent == .background && parameters.expertOffload == nil))
                    ? self.trexExpertOffloadOverride[modelName]
                    : parameters.expertOffload

                let localRequest = LocalGenerationRequest(
                    modelId: modelId,
                    modelName: modelName,
                    directory: directory,
                    messages: localMessages,
                    rawPrompt: rawPrompt,
                    tools: localTools,
                    templateContext: templateResolved.templateContext,
                    sampling: sampling,
                    maxTokensExplicit: parameters.maxTokensExplicit,
                    admissionPositionLimit: parameters.admissionPositionLimit,
                    stopSequences: filteredStopSequences,
                    prefixCache: self.buildLocalPrefixCachePlan(
                        runtimeSettings: runtimeSettings,
                        keepCacheInRAM: effectiveKeepCache
                    ),
                    sessionId: parameters.sessionId,
                    conversationChainId: parameters.sessionId,
                    suppressProgressUI: parameters.suppressProgressUI,
                    interactive: parameters.loadIntent == .interactive,
                    maxBatchSize: maxBatch,
                    speculationEnabled: parameters.speculativeDecoding
                        ?? (runtimeSettings.mtp.mode != .off && backendSettings.trexSpeculation != .off ? nil : false),
                    auxiliaryCacheIntent: parameters.auxiliaryCacheIntent,
                    cacheIntent: cacheIntent,
                    cacheStableRoot: parameters.cacheStableSystemPrefix != nil ? true : nil,
                    cacheSalt: parameters.cacheSalt,
                    promptCacheKey: parameters.promptCacheKey,
                    skipPrefixCache: parameters.skipPrefixCache,
                    thinking: templateResolved.thinking,
                    reasoningEffort: templateResolved.reasoningEffort,
                    thinkingBudget: parameters.reasoningBudgetTokens,
                    responseFormatJSON: responseFormatJSON,
                    toolArgumentConstraints: parameters.toolArgumentConstraints,
                    choicePriors: parameters.choicePriors,
                    parallelToolCalls: parameters.parallelToolCalls
                        ?? parameters.responsesProviderOptions?.parallelToolCalls,
                    logprobs: parameters.logprobs,
                    topLogprobs: parameters.topLogprobs,
                    logitBias: parameters.logitBias,
                    suppressedTokens: parameters.suppressedTokens,
                    doSample: parameters.doSample,
                    contextLengthCap: resolvedContextLengthCap,
                    ignoreEos: parameters.ignoreEos,
                    keepCacheInRAM: effectiveKeepCache,
                    expertOffload: effectiveExpertOffload
                )

                try self.validateParentRetention(parentRetention, target: modelName)
                let upstream = try await trex.generate(localRequest)
                do {
                    try self.validateParentRetention(parentRetention, target: modelName)
                } catch {
                    // Cancel and drain the started stream so its ModelLease and
                    // MetalGate never leak if the parent retention expired across
                    // the `trex.generate` suspension boundary.
                    let cancelTask = Task {
                        for try await _ in upstream.events { break }
                    }
                    cancelTask.cancel()
                    _ = try? await cancelTask.value
                    await upstream.waitForProducerDrain()
                    throw error
                }
                return (wasColdLoad: loadOutcome.wasColdLoad, upstream: upstream)
            }

            await InferenceActivityRegistry.shared.installCancellation(id: activityID) {
                loadAndSubmitTask.cancel()
            }

            let (_, upstream) = try await withTaskCancellationHandler {
                try await loadAndSubmitTask.value
            } onCancel: {
                loadAndSubmitTask.cancel()
            }

            if !wasResident || trexResidentWeights[modelName] == nil {
                let bytes = await trex.residentWeightBytes(modelName: modelName)
                if bytes > 0 {
                    trexResidentWeights[modelName] = Int64(clamping: bytes)
                }
            }

            await InferenceActivityRegistry.shared.update(id: activityID, phase: .prefilling)

            let (wrappedStream, continuation) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
            let genID = allocateGenerationTaskID()
            let wrapperTask = Task<Void, Never> {
                var firstOutputSeen = false
                do {
                    for try await ev in upstream.events {
                        if Task.isCancelled { break }
                        switch ev {
                        case .tokens, .reasoning, .toolInvocation, .toolCallProgress:
                            if !firstOutputSeen {
                                firstOutputSeen = true
                                SwapPressureMonitor.shared.noteFirstOutput(model: modelName)
                                await InferenceActivityRegistry.shared.update(
                                    id: activityID,
                                    phase: .generating
                                )
                            }
                        case .completionInfo:
                            await InferenceActivityRegistry.shared.update(
                                id: activityID,
                                phase: .finishing
                            )
                        default:
                            break
                        }
                        continuation.yield(ev)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
                // Wait for the TREX producer to release `ModelLease` before arming idle
                // residency, so ALL entry points (`respondWithTools`, `streamRawText`,
                // `streamWithTools`, `streamResponseEvents`) arm idle timers on completion.
                await upstream.waitForProducerDrain()
                await self.scheduleIdleResidency(for: modelName)
                self.clearGenerationTask(id: genID)
                await InferenceActivityRegistry.shared.finish(id: activityID)
                Task { await self.refreshAutomaticDiskCacheCapsIfDue() }
            }
            activeGenerationTasks[genID] = ActiveGenerationRecord(
                modelName: modelName,
                task: wrapperTask
            )
            continuation.onTermination = { @Sendable termination in
                if case .cancelled = termination {
                    wrapperTask.cancel()
                }
            }
            await InferenceActivityRegistry.shared.installCancellation(id: activityID) {
                wrapperTask.cancel()
            }

            return ModelRuntimeEventStream(
                events: wrappedStream,
                waitForProducerDrain: {
                    await withTaskCancellationHandler {
                        await wrapperTask.value
                    } onCancel: {
                        wrapperTask.cancel()
                    }
                }
            )
        } catch {
            // Reconcile with live TREX residency so a model committed right as
            // cancellation arrived is never orphaned outside ModelRuntime.
            let liveTrexResidents = Set(await trex.residentModelNames())
            if liveTrexResidents.contains(modelName) {
                if !trexResidentModels.contains(modelName) {
                    trexResidentModels.insert(modelName)
                    if residentMetadata[modelName] == nil {
                        residentMetadata[modelName] = ResidentMetadata(
                            identity: ModelResidencyIdentity(modelName: modelName, generation: UUID()),
                            childOwnershipToken: callerOwnershipToken
                        )
                    }
                    publishResidencyChange(reason: .load)
                }
                if error is CancellationError, !wasResident, await ModelLease.shared.count(for: modelName) == 0 {
                    _ = await unload(name: modelName, reason: .explicit)
                } else {
                    await scheduleIdleResidency(for: modelName)
                }
            } else {
                if !wasResident {
                    SwapPressureMonitor.shared.endEpisodeOnLoadFailure(
                        model: modelName,
                        residentCount: allResidentModelNames.count
                    )
                }
                await ModelResidencyManager.shared.cancel(modelName: modelName)
                await scheduleIdleResidency(for: modelName)
            }
            await InferenceActivityRegistry.shared.finish(id: activityID)
            throw error
        }
    }

    nonisolated static func makeTrexTools(
        tools: [Tool]?,
        toolChoice: ToolChoiceOption?
    ) -> [[String: JSONValue]]? {
        guard let tools, !tools.isEmpty else { return nil }
        if case .none? = toolChoice { return nil }
        return tools.map { spec in
            spec.toTokenizerToolSpec().mapValues { convertSendableToJSONValue($0) }
        }
    }

    nonisolated static func makeLocalChatMessages(
        _ messages: [ChatMessage],
        preserveStructuredToolHistory: Bool
    ) throws -> [LocalChatMessage] {
        var out: [LocalChatMessage] = []
        out.reserveCapacity(messages.count)
        for m in messages {
            let allowsMedia = (m.role != "system" && m.role != "developer" && m.role != "assistant")
            var media: [LocalMediaAttachment] = []
            if allowsMedia {
                for (index, urlString) in m.imageUrls.enumerated() {
                    if urlString.prefix(5).lowercased() == "data:" {
                        guard let commaIndex = urlString.firstIndex(of: ","),
                            urlString[..<commaIndex].lowercased().hasPrefix("data:image/"),
                            urlString[..<commaIndex].lowercased().hasSuffix(";base64")
                        else {
                            throw ImageInputError(imageIndex: index, reason: "invalid image data URL.")
                        }
                        let header = String(urlString[..<commaIndex])
                        let mime = header
                            .replacingOccurrences(of: "data:", with: "")
                            .replacingOccurrences(of: ";base64", with: "")
                        let base64String = String(urlString[urlString.index(after: commaIndex)...])
                        guard let data = Data(base64Encoded: base64String), !data.isEmpty else {
                            throw ImageInputError(imageIndex: index, reason: "invalid or empty base64 image data.")
                        }
                        media.append(.imageData(data, mimeType: mime))
                    } else if let url = URL(string: urlString), url.scheme != nil {
                        media.append(.imageURL(url))
                    } else {
                        throw ImageInputError(imageIndex: index, reason: "invalid image URL.")
                    }
                }
                for urlString in m.videoUrls {
                    if urlString.hasPrefix("data:video/"),
                        let url = materializeMediaDataUrl(urlString, defaultExtension: "mp4")
                    {
                        media.append(.videoURL(url))
                    } else if let url = URL(string: urlString) {
                        media.append(.videoURL(url))
                    }
                }
                for (data, format, localSamples) in m.audioInputsWithLocalSamples {
                    if let localSamples {
                        let wav = LocalMediaCodecs.encodePCMToWAV(
                            samples: localSamples.samples,
                            sampleRate: localSamples.sampleRate
                        )
                        media.append(.audioData(wav, sampleRate: localSamples.sampleRate))
                    } else if let bytes = Data(base64Encoded: data), !bytes.isEmpty {
                        let ext = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if ext == "wav" || ext.isEmpty {
                            media.append(.audioData(bytes, sampleRate: 16_000))
                        } else if let file = materializeMediaDataUrlResult(
                            "data:audio/\(ext);base64,\(data)",
                            defaultExtension: ext
                        ) {
                            media.append(.audioURL(file.url))
                        }
                    }
                }
            }

            switch m.role {
            case "system", "developer":
                out.append(
                    LocalChatMessage(
                        role: m.role == "developer" ? .developer : .system,
                        content: m.content ?? "",
                        name: m.name,
                        mediaAttachments: []
                    )
                )
            case "assistant":
                let content = m.content ?? ""
                let toolCalls: [LocalChatMessage.ToolCallRecord] =
                    preserveStructuredToolHistory
                    ? (m.tool_calls ?? []).map {
                        LocalChatMessage.ToolCallRecord(
                            id: $0.id,
                            name: $0.function.name,
                            argumentsJSON: $0.function.arguments
                        )
                    }
                    : []
                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (m.reasoning_content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    && toolCalls.isEmpty
                {
                    continue
                }
                out.append(
                    LocalChatMessage(
                        role: .assistant,
                        content: content,
                        reasoningContent: m.reasoning_content,
                        toolCalls: toolCalls,
                        name: m.name,
                        mediaAttachments: []
                    )
                )
            case "tool":
                if preserveStructuredToolHistory {
                    out.append(
                        LocalChatMessage(
                            role: .tool,
                            content: m.content ?? "",
                            toolCallId: m.tool_call_id,
                            name: m.name,
                            mediaAttachments: media
                        )
                    )
                } else if let content = m.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.append(
                        LocalChatMessage(
                            role: .user,
                            content: "Tool result: \(content)",
                            name: m.name,
                            mediaAttachments: media
                        )
                    )
                }
            default:
                out.append(
                    LocalChatMessage(
                        role: .user,
                        content: m.content ?? "",
                        name: m.name,
                        mediaAttachments: media
                    )
                )
            }
        }
        return out
    }

    private nonisolated static func convertSendableToJSONValue(_ value: Any) -> JSONValue {
        switch value {
        case is NSNull:
            return .null
        case let v as JSONValue:
            return v
        case let b as Bool:
            return .bool(b)
        case let i as Int:
            return .number(Double(i))
        case let d as Double:
            return .number(d)
        case let f as Float:
            return .number(Double(f))
        case let s as String:
            return .string(s)
        case let arr as [Any]:
            return .array(arr.map { convertSendableToJSONValue($0) })
        case let dict as [String: Any]:
            return .object(dict.mapValues { convertSendableToJSONValue($0) })
        default:
            return .string(String(describing: value))
        }
    }

    /// Preserve the entire tool batch before handing it to the agent loop.
    /// A closed invocation is not the end of the model's response: another
    /// call may arrive in a later chunk. Native callers dispatch at the logical
    /// completion event; full-response APIs retain their EOF/error contract.
    /// Normal dispatch never cancels the cache-owning upstream drain.
    nonisolated static func bridgeToolEventStream(
        _ events: AsyncThrowingStream<ModelRuntimeEvent, Error>,
        collectCompleteResponse: Bool = false
    ) -> AsyncThrowingStream<String, Error> {
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let producerTask = Task {
            var publishedTerminal = false
            var completedTools: [ServiceToolInvocation] = []
            var terminalStopReason: String?
            var cachedInputTokens: Int?
            var hasCompletedToolPreview = false
            let traceID = PrefillDebugLog.shared.isEnabled ? UUID().uuidString : ""

            func finishTools() {
                if !completedTools.isEmpty, terminalStopReason != "length" {
                    PrefillDebugLog.shared.log(
                        "TOOL-BATCH published id=\(traceID) count=\(completedTools.count) completeResponse=\(collectCompleteResponse)"
                    )
                }
                do {
                    try Self.throwIfTools(completedTools, stopReason: terminalStopReason)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            do {
                for try await ev in events {
                    if Task.isCancelled {
                        continuation.finish()
                        // A buffered next() may finish just before cancellation.
                        // Reach next() again so the upstream stream receives it;
                        // returning here can skip its onTermination cleanup.
                        continue
                    }
                    // Only logical completion closes the batch. Any wrapper
                    // cleanup after it still owns its generation/cache lease.
                    if publishedTerminal { continue }

                    if case .cachedInputTokenCount(let count) = ev {
                        cachedInputTokens = count
                        continue
                    }
                    if case .completionInfo(
                        let tokenCount,
                        let tokensPerSecond,
                        let unclosedReasoning,
                        let stopReason,
                        let promptTokensPerSecond,
                        let mtp
                    ) = ev {
                        terminalStopReason = stopReason
                        continuation.yield(
                            StreamingStatsHint.encode(
                                tokenCount: tokenCount,
                                tokensPerSecond: tokensPerSecond,
                                unclosedReasoning: unclosedReasoning,
                                stopReason: stopReason,
                                prefillTokensPerSecond: promptTokensPerSecond,
                                cachedInputTokenCount: cachedInputTokens,
                                mtp: mtp
                            )
                        )
                        if !collectCompleteResponse, !completedTools.isEmpty {
                            publishedTerminal = true
                            finishTools()
                        }
                        continue
                    }
                    switch ev {
                    case .inputTokenCount(let count):
                        continuation.yield(StreamingInputTokenHint.encode(count))
                    case .tokens(let s):
                        if !s.isEmpty { continuation.yield(s) }
                    case .reasoning(let s):
                        if !s.isEmpty {
                            continuation.yield(StreamingReasoningHint.encode(s))
                        }
                    case .prefillProgress(let progress):
                        continuation.yield(StreamingPrefillProgressHint.encode(progress))
                    case .toolCallProgress(let envelopeDelta):
                        // Live preview of the tool-call envelope as it is
                        // written. Emitted before the committed
                        // `.toolInvocation`.
                        // Encoded behind the `\u{FFFE}` sentinel so it never
                        // reaches the visible token stream or the OpenAI wire —
                        // only the native ChatView decodes it, to keep the
                        // tool-call card alive instead of showing a frozen
                        // spinner during a long file-write call.
                        if !envelopeDelta.isEmpty {
                            if hasCompletedToolPreview {
                                // The next envelope is a different call, not
                                // another fragment of the prior canonical args.
                                continuation.yield(StreamingToolHint.encode(""))
                                hasCompletedToolPreview = false
                            }
                            continuation.yield(
                                StreamingToolCallProgressHint.encode(envelopeDelta)
                            )
                        }
                    case .toolInvocation(let name, let argsJSON):
                        completedTools.append(
                            ServiceToolInvocation(toolName: name, jsonArguments: argsJSON)
                        )
                        PrefillDebugLog.shared.log(
                            "TOOL-BATCH parsed id=\(traceID) index=\(completedTools.count - 1) name=\(name)"
                        )
                        if !collectCompleteResponse {
                            // Preview is immediate; execution waits for the
                            // full ordered batch, including delayed calls.
                            continuation.yield(StreamingToolHint.encode(name))
                            continuation.yield(StreamingToolHint.encodeArgs(argsJSON))
                            hasCompletedToolPreview = true
                        }
                    case .logprobs(let items) where !items.isEmpty:
                        continuation.yield(StreamingLogprobsHint.encode(items))
                    case .reasoningBudget(let report):
                        continuation.yield(StreamingReasoningBudgetHint.encode(report))
                    case .completionMetadata(let metadata):
                        continuation.yield(StreamingCompletionMetadataHint.encode(metadata))
                    case .completionInfo, .cachedInputTokenCount, .logprobs:
                        continue
                    }
                }
                if Task.isCancelled {
                    continuation.finish()
                } else if !publishedTerminal {
                    // Clean EOF also supports producers without a stats event.
                    finishTools()
                }
            } catch {
                if Task.isCancelled {
                    continuation.finish()
                } else if !publishedTerminal {
                    continuation.finish(throwing: error)
                } else {
                    // Success or exhaustion has already reached the consumer.
                    // Keep a later cache-drain failure visible without
                    // publishing a second terminal result.
                    genLog.error(
                        "tool-response drain failed after completion: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        }

        continuation.onTermination = { @Sendable termination in
            // `.finished` includes finish-by-throw used for tool dispatch.
            // Only a real consumer cancellation owns cancellation of the
            // engine stream; normal tool dispatch must preserve terminal drain.
            if case .cancelled = termination {
                producerTask.cancel()
            }
        }

        return stream
    }

    // MARK: - Static helpers (nonisolated)

    /// Computes a deterministic legacy hash from system content and tool names.
    /// Used by the HTTP API to expose a prefix_hash field in responses.
    public nonisolated static func computePrefixHash(
        systemContent: String,
        toolNames: [String]
    ) -> String {
        PromptPrefixHasher.hash(systemContent: systemContent, toolNames: toolNames)
    }

    /// Computes a deterministic hash from system content and the exact
    /// canonical tool payloads handed to the tokenizer/chat template.
    nonisolated static func computePrefixHash(
        systemContent: String,
        tools: [Tool]
    ) -> String {
        PromptPrefixHasher.hash(systemContent: systemContent, tools: tools)
    }

    /// Build the `GenerateParameters` value handed to `BatchEngine.generate`.
    ///
    /// We deliberately do NOT pass `maxKVSize`. Cache sizing is owned by
    /// vmlx-swift's `CacheCoordinator` and by each model's own
    /// architecture (sliding-window attention layers carry a fixed per-layer
    /// cache window — Gemma-4's is 1024). Forcing a global rotating window
    /// from the app layer here historically caused
    /// `[broadcast_shapes] (1,1,1,N) and (1,16,1,1024)` crashes on the
    /// first decode step. Per OSAURUS-INTEGRATION.md, the only inputs the
    /// engine wants from us are temperature / topP / topK / minP / maxTokens /
    /// penalties / stop sequences. `stopSequences` becomes `extraStopStrings` — the
    /// library matches against the post-reasoning, post-tool-call `.chunk`
    /// stream and halts with `.info(stopReason: .stop)` on a hit.
    /// Apply the server performance settings that act through process-level
    /// engine policy rather than per-call parameters. Called before every
    /// model load so a settings change takes effect on the next load:
    ///  - tiedHeadCodec -> TiedHeadQuantizationPolicy (vmlx loader consults
    ///    it; only applies to quantized bundles whose tied head ships
    ///    unquantized — see VMLXServerPerformanceSettings docs)
    ///  - compiledDecode -> VMLX_ENABLE_UNSAFE_COMPILE process gate (vmlx
    ///    keeps MLX compile globally opt-in pending the PR #1173
    ///    model-switch corruption root cause; the per-request flag is set
    ///    in makeGenerateParameters)
    ///  - memorySafety.mode -> CacheStoreBudget.policy (the prefix-cache store
    ///    runs inside the decode loop and has no settings handle, so the user's
    ///    safety level has to be pushed to it; without this the store gates
    ///    against raw physical RAM and the Memory Safety section is decorative
    ///    for that decision)
    nonisolated static func applyPerformancePolicy(_ settings: VMLXServerRuntimeSettings) {
        let perf = settings.effectivePerformance
        if let quant = perf.tiedHeadCodec.quantization {
            TiedHeadQuantizationPolicy.current = .init(
                bits: quant.bits,
                groupSize: quant.groupSize
            )
        } else {
            TiedHeadQuantizationPolicy.current = nil
        }
        if perf.compiledDecode {
            setenv("VMLX_ENABLE_UNSAFE_COMPILE", "1", 1)
        } else {
            unsetenv("VMLX_ENABLE_UNSAFE_COMPILE")
        }
        CacheStoreBudget.policy = cacheStorePolicy(for: settings)
    }

    nonisolated static func cacheStorePolicy(
        for settings: VMLXServerRuntimeSettings
    ) -> CacheStorePolicy {
        if ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(for: settings) {
            return CacheStorePolicy(headroomFraction: 1.0)
        }
        return settings.memorySafety.mode.cacheStorePolicy
    }

    /// Repetition-penalty lookback when no multiplicative penalty is in
    /// effect. vmlx does not install the processor in that case, so the value
    /// is inert; it is kept at the engine's standard 20 for parity.
    nonisolated static let repetitionContextSizeWithoutPenalty = 20

    /// Repetition-penalty lookback when an effective penalty > 1.0 is set
    /// (bundle `repetition_penalty`, server Sampling Default, or request).
    ///
    /// vmlx applies the HF-style penalty over a ring of the last N generated
    /// tokens, so a repeat unit longer than N is never penalised at all.
    /// Raptor-v0.5-8B-A1B-JANG_6M (bundle penalty 1.05, no presence /
    /// frequency penalty) repeated a ~25-token sentence ("Roster — Wana UW is
    /// the only one with no activity this window (last action Aug 31,
    /// 2026).") five times verbatim after four tool steps: every token of the
    /// sentence had already scrolled out of the 20-token ring by the time it
    /// came round again. 64 covers a long sentence or a short paragraph.
    ///
    /// Deliberately small (<= 128): a long lookback over-penalises tokens that
    /// legitimately recur inside one turn — turn-boundary / role sentinels,
    /// code punctuation, table pipes and separators — and degrades structured
    /// output. This is the multiplicative penalty's window only; it is never a
    /// presence/frequency default and installs nothing when no penalty is set.
    nonisolated static let repetitionContextSizeWithPenalty = 64

    /// Pick the repetition lookback for a resolved penalty. An explicit
    /// `override` (a caller/bundle/request that names the window) always
    /// wins; otherwise a penalty > 1.0 widens the window to
    /// `repetitionContextSizeWithPenalty`, and no penalty keeps the inert
    /// standard `repetitionContextSizeWithoutPenalty`.
    nonisolated static func resolveRepetitionContextSize(
        repetitionPenalty: Float?,
        override: Int? = nil
    ) -> Int {
        if let override, override > 0 {
            return override
        }
        if let repetitionPenalty, repetitionPenalty > 1.0 {
            return repetitionContextSizeWithPenalty
        }
        return repetitionContextSizeWithoutPenalty
    }

    nonisolated static func makeGenerateParameters(
        temperature: Float,
        maxTokens: Int,
        topP: Float,
        topK: Int = 0,
        minP: Float = 0,
        suppressTokens: [Int] = [],
        repetitionPenalty: Float?,
        presencePenalty: Float? = nil,
        frequencyPenalty: Float? = nil,
        randomSeed: UInt64? = nil,
        stopSequences: [String] = [],
        draftStrategy: MLXLMCommon.DraftStrategy? = nil,
        enableCompiledBatchDecode: Bool = true,
        prefillStepSize: Int? = nil,
        modelName: String? = nil,
        repetitionContextSize: Int? = nil
    ) -> MLXLMCommon.GenerateParameters {
        // Laguna no longer needs a forced repetition penalty: the prior 1.15 /
        // ctx-256 default was masking a vmlx YaRN `_mscale` bug (pinned to 1.0,
        // stripping the trained ~1.42x q/k scaling) and a chat-template double-BOS
        // bug. Both are fixed in the engine, so rep=1.0 and rep=1.15 now produce
        // identical coherent output. Drop the laguna special-case — it also drove
        // a TokenRing index-out-of-range crash on longer prompts at ctx 256. A
        // caller-supplied penalty still applies.
        let resolvedRepetitionPenalty = repetitionPenalty
        let resolvedRepetitionContextSize = resolveRepetitionContextSize(
            repetitionPenalty: resolvedRepetitionPenalty,
            override: repetitionContextSize
        )
        var params = MLXLMCommon.GenerateParameters(
            maxTokens: maxTokens,
            enableCompiledBatchDecode: enableCompiledBatchDecode,
            temperature: temperature,
            topP: topP,
            topK: topK,
            minP: minP,
            repetitionPenalty: resolvedRepetitionPenalty,
            repetitionContextSize: resolvedRepetitionContextSize,
            extraStopStrings: stopSequences,
            suppressTokens: suppressTokens
        )
        // OpenAI additive penalties: vmlx implements both natively
        // (PresencePenaltyContext / FrequencyPenaltyContext). 0 is the
        // OpenAI "no penalty" default — treat as unset; negative values
        // (valid OpenAI range -2...2) pass through.
        if let presencePenalty, presencePenalty != 0 {
            params.presencePenalty = presencePenalty
        }
        if let frequencyPenalty, frequencyPenalty != 0 {
            params.frequencyPenalty = frequencyPenalty
        }
        // Deterministic sampling: the client seed must reach the engine's
        // per-request sampler RandomState. vmlx samplers never consult
        // MLXRandom's global state, so global seeding cannot substitute.
        params.randomSeed = randomSeed
        params.draftStrategy = draftStrategy
        if let prefillStepSize, prefillStepSize > 0 {
            params.prefillStepSize = prefillStepSize
        }
        // Experimental solo compiled decode (server settings performance
        // group). The engine additionally requires the process-level
        // VMLX_ENABLE_UNSAFE_COMPILE gate set by applyPerformancePolicy,
        // so a stale parameter alone can never engage compile.
        params.enableCompiledDecode =
            ServerRuntimeSettingsStore.snapshot().effectivePerformance.compiledDecode
        return params
    }

    private nonisolated static func resolveNativeMTPLaunchPlan(
        modelName: String,
        modelDirectory: URL,
        settings: VMLXServerRuntimeSettings
    ) throws -> NativeMTPLaunchPlan {
        let configData = try? Data(contentsOf: modelDirectory.appendingPathComponent("config.json"))
        if ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(modelName, configData: configData) {
            try NativeMTPAdmission().validateLoad(settings: settings, externalDrafterSelected: false)
            let memorySafetyPlan = Self.resolveMemorySafetyLoadPlan(
                modelName: modelName,
                modelDirectory: modelDirectory,
                settings: settings,
                baseLoadConfiguration: .osaurusProduction,
                inspectBundleFacts: false
            )
            return NativeMTPLaunchPlan(
                loadConfiguration: memorySafetyPlan.loadConfiguration,
                draftStrategy: nil,
                statusLine: nil,
                reason: "MiMo/N2 JANG text runtime is not an MTP bundle; using autoregressive load.",
                memorySafetySummary: memorySafetyPlan.displaySummary
            )
        }
        let jangConfig = try? JangLoader.loadConfig(at: modelDirectory)
        let status: MTPBundleStatus?
        do {
            status = try MTPBundleInspector.inspect(
                modelDirectory: modelDirectory,
                jangConfig: jangConfig
            )
        } catch {
            genLog.error(
                "native MTP inspection failed for \(modelDirectory.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            if settings.mtp.mode == .forceOn {
                throw NativeMTPAdmission.Refusal(reason: "Bundle inspection failed: \(error.localizedDescription)")
            }
            let memorySafetyPlan = Self.resolveMemorySafetyLoadPlan(
                modelName: modelName,
                modelDirectory: modelDirectory,
                settings: settings,
                baseLoadConfiguration: .osaurusProduction,
                inspectBundleFacts: true
            )
            return NativeMTPLaunchPlan(
                loadConfiguration: memorySafetyPlan.loadConfiguration,
                draftStrategy: nil,
                statusLine: nil,
                reason: "MTP inspection failed; using autoregressive load.",
                memorySafetySummary: memorySafetyPlan.displaySummary
            )
        }

        let launch = settings.resolvedMTPLaunch(
            configData: configData,
            jangConfig: jangConfig,
            status: status
        )
        let admission = NativeMTPAdmission(
            configData: configData,
            jangConfig: jangConfig,
            status: status,
            // A drafter that ships in, or was selected for, this bundle: DFlash 2 (selected or
            // bundled `dflash2/`), a bundled Uno adapter (`uno/`, validated against the bundle by
            // the engine), or a DeepSeek-V4.1 bundle's `dspark/` head. Per-request admission then
            // keeps the loaded strategy instead of re-deriving native MTP, which would drop it.
            externalDrafterSelected: settings.resolvedDFlash2Selection(
                configData: configData, bundleDirectory: modelDirectory) != nil
                || settings.bundledUnoAdapter(
                    configData: configData, bundleDirectory: modelDirectory) != nil
                || settings.bundledDSparkDrafter(
                    configData: configData, bundleDirectory: modelDirectory) != nil
        )
        try admission.validateLoad(
            settings: settings,
            externalDrafterSelected: admission.externalDrafterSelected
        )
        let loadConfiguration = settings.resolvedLoadConfiguration(
            base: .osaurusProduction,
            configData: configData,
            jangConfig: jangConfig,
            status: status,
            bundleDirectory: modelDirectory
        )
        // Resolve the loaded strategy WITHOUT the draft-token limit: the limit
        // is a per-request clamp (`requestDraftStrategy`), not a load input.
        // Baking it in here froze the clamped depth into the holder, so after
        // "limit 1" a later "limit 2" or Auto stayed at depth 1 until a full
        // reload — observed live from the picker ladder.
        var unclampedSettings = settings
        unclampedSettings.mtp.draftTokenLimit = nil
        let draftStrategy = unclampedSettings.resolvedMTPDraftStrategy(
            configData: configData,
            jangConfig: jangConfig,
            status: status,
            bundleDirectory: modelDirectory
        )
        // `DFlash2TokenIterator` resolves its width as
        // `requestedBlockSize ?? config.blockSize`. Mirror exactly that, from
        // the same drafter metadata, so the number shown is the number that
        // drafted rather than a UI-side guess. Nil unless DFlash 2 is what
        // actually resolved — a value here would otherwise imply a drafter is
        // running when none is.
        let dflash2BlockSize: Int? = {
            guard draftStrategy?.dflash2DrafterPath != nil,
                let selection = settings.resolvedDFlash2Selection(
                    configData: configData, bundleDirectory: modelDirectory)
            else { return nil }
            return settings.mtp.dflash2BlockSize ?? selection.blockSize
        }()

        // A width below the runtime's floor cannot draft. `DFlash2TokenIterator`
        // throws `blockSizeTooSmall`, and BatchEngine's solo-fast-path catch
        // turns any such throw into a zero-token stream stamped `.cancelled` —
        // so the user sees "I wasn't able to generate a response to that.
        // Please try rephrasing your request." on every turn, with nothing in
        // the UI or the app log pointing at the setting that caused it.
        //
        // This is NOT a new limit: the runtime already refuses this width. It
        // drops the drafter so the request degrades to ordinary decoding —
        // exactly what a missing drafter folder already does in
        // `resolvedDFlash2Selection` — and names the reason instead of
        // blaming the user's prompt.
        if let width = dflash2BlockSize, width < Self.dflash2MinimumBlockSize {
            let downgrade =
                "DFlash 2 block size \(width) is below the runtime minimum of "
                + "\(Self.dflash2MinimumBlockSize); drafting is off and this model "
                + "is decoding normally."
            genLog.error(
                "dflash2 width unusable model=\(modelName, privacy: .public) width=\(width, privacy: .public)"
            )
            let memorySafetyPlan = Self.resolveMemorySafetyLoadPlan(
                modelName: modelName,
                modelDirectory: modelDirectory,
                settings: settings,
                baseLoadConfiguration: loadConfiguration,
                inspectBundleFacts: true
            )
            return NativeMTPLaunchPlan(
                loadConfiguration: memorySafetyPlan.loadConfiguration,
                draftStrategy: nil,
                dflash2BlockSize: nil,
                statusLine: status?.statusLine,
                reason: downgrade,
                memorySafetySummary: memorySafetyPlan.displaySummary,
                admission: admission
            )
        }
        let memorySafetyPlan = Self.resolveMemorySafetyLoadPlan(
            modelName: modelName,
            modelDirectory: modelDirectory,
            settings: settings,
            baseLoadConfiguration: loadConfiguration,
            inspectBundleFacts: true
        )

        let effectiveReason: String = {
            if let width = dflash2BlockSize, case .dflash2 = draftStrategy {
                return "Bundled DFlash 2 drafter active (block \(width))"
            }
            return launch.reason
        }()

        return NativeMTPLaunchPlan(
            loadConfiguration: memorySafetyPlan.loadConfiguration,
            draftStrategy: draftStrategy,
            dflash2BlockSize: dflash2BlockSize,
            statusLine: status?.statusLine,
            reason: effectiveReason,
            memorySafetySummary: memorySafetyPlan.displaySummary,
            admission: admission
        )
    }

    private nonisolated static func resolveMemorySafetyLoadPlan(
        modelName: String,
        modelDirectory: URL,
        settings: VMLXServerRuntimeSettings,
        baseLoadConfiguration: LoadConfiguration,
        inspectBundleFacts: Bool,
        request: VMLXMemoryRequestEstimate? = nil
    ) -> VMLXResolvedMemorySafetyPlan {
        let bundleFacts =
            inspectBundleFacts
            ? LoadBundleFacts.inspect(bundleURL: modelDirectory)
            : nil
        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings,
            baseLoadConfiguration: baseLoadConfiguration,
            bundleFacts: bundleFacts,
            host: MemoryStatus.snapshot(),
            request: request
        )
        if !plan.blockingIssues.isEmpty {
            let issueSummary = plan.blockingIssues
                .map { "\($0.field): \($0.message)" }
                .joined(separator: "; ")
            genLog.warning(
                "loadContainer: memory safety plan produced blocking issues for \(modelName, privacy: .public): \(issueSummary, privacy: .public)"
            )
        }
        return plan
    }

    /// Re-resolves the speculative strategy from CURRENT settings on every
    /// request, instead of reusing the one frozen into the holder at load.
    ///
    /// The MTP head's presence is a load-time fact, but the DEPTH is not: it is
    /// a per-request parameter, and the server's draft-token limit only clamps
    /// it downward. Freezing it at load meant a depth change had to evict the
    /// model to take effect — a full 27B reload for a value the next generate
    /// could simply have read.
    ///
    /// Turning MTP off is honoured here too: the loaded head is left in the
    /// graph (unloading it is what a reload is for) but no longer drafts, so
    /// switching back on is instant.
    nonisolated static func requestDraftStrategy(
        _ loaded: MLXLMCommon.DraftStrategy?,
        mtp settings: VMLXServerMTPSettings? = nil
    ) -> MLXLMCommon.DraftStrategy? {
        let mtp = settings ?? ServerRuntimeSettingsStore.snapshot().mtp
        if mtp.mode == .off { return nil }
        guard case .some(.nativeMTP(let depth, let verifierMode)) = loaded else {
            // DFlash 2 and the no-drafter case are load-time decisions.
            return loaded
        }
        // Match resolvedMTPLaunch: explicit depth takes precedence over the
        // legacy Auto draft-token cap, regardless of the resident head's depth.
        // It sets the initial depth and the request's exploration ceiling.
        if mtp.mode == .forceOn, let manual = mtp.explicitDepth,
            (1 ... 3).contains(manual)
        {
            return .nativeMTP(depth: manual, verifierMode: verifierMode)
        }
        guard let limit = mtp.draftTokenLimit, limit > 0, limit < depth else {
            return loaded
        }
        return .nativeMTP(depth: limit, verifierMode: verifierMode)
    }

    // Native MTP preserves the resolved request sampler. Selecting a depth
    // changes speculation policy, not the model's generation defaults.

    /// Public projection of a resident model's native-MTP RESOLUTION — the
    /// load-time launch result and the draft strategy a request issued NOW
    /// would run under the current settings snapshot. This is independent
    /// evidence for harnesses that must PROVE which decode path a run was
    /// configured for (osaurus#2526): generated-token stats alone cannot
    /// distinguish "MTP off" from "MTP requested but gate-excluded".
    public struct MTPResolutionSnapshot: Sendable, Equatable {
        /// Resident model this resolution belongs to (exact holder name).
        public let modelName: String
        /// Load-time launch status line from the resolved MTP plan
        /// (nil = the load recorded no MTP status).
        public let loadStatus: String?
        /// Load-time reason (why MTP engaged, was blocked, or was skipped).
        public let loadReason: String?
        /// The strategy a request would run RIGHT NOW under current
        /// settings: "none" for plain AR, "native_mtp:dN·…" when native
        /// MTP is configured.
        public let requestStrategy: String
        /// Configured native-MTP depth of `requestStrategy` (nil = not
        /// native MTP). This is the CONFIGURED depth; adaptive execution
        /// may run a lower/higher active depth without changing it.
        public let requestConfiguredDepth: Int?
    }

    /// Resolution snapshot for a resident model, matched by exact name
    /// first, then case-insensitively, then — when exactly one local model
    /// is resident — that model (its own name is reported, so a mismatch
    /// stays visible). nil when no resident model matches: callers must
    /// treat that as "resolution unavailable", never as "MTP off".
    /// Merged snapshot of the last effective generation settings across vMLX and
    /// TREX residents. Nonisolated so admin/UI diagnostics stay responsive while
    /// `ModelRuntime` is busy with a load or teardown.
    nonisolated func lastEffectiveGenerationSettingsSnapshot() async
        -> [String: MLXBatchAdapter.EffectiveGenerationSettings]
    {
        var merged = await MLXBatchAdapter.lastEffectiveGenerationSettingsSnapshot()
        if let trex = LocalRuntimeBackends.trexText {
            let trexSnapshot = await trex.lastEffectiveGenerationSettingsSnapshot()
            for (name, settings) in trexSnapshot {
                merged[name] = settings
            }
        }
        return merged
    }

    /// Merged snapshot of the last completed speculative-decoding stats across
    /// vMLX and TREX residents.
    nonisolated func lastMTPStatsSnapshot() async -> [String: MTPStatsSummary] {
        var merged = await MLXBatchAdapter.lastMTPStatsSnapshot()
        if let trex = LocalRuntimeBackends.trexText {
            let trexSnapshot = await trex.lastMTPStatsSnapshot()
            for (name, stats) in trexSnapshot {
                merged[name] = stats
            }
        }
        return merged
    }

    public static func mtpResolution(forModel name: String) async -> MTPResolutionSnapshot? {
        await shared.mtpResolutionSnapshot(forModel: name)
    }

    private func mtpResolutionSnapshot(forModel name: String) async -> MTPResolutionSnapshot? {
        let holder: SessionHolder?
        if let exact = modelCache.values.first(where: { $0.name == name }) {
            holder = exact
        } else if let ci = modelCache.values.first(where: {
            $0.name.lowercased() == name.lowercased()
        }) {
            holder = ci
        } else {
            holder = nil
        }
        if let holder {
            let strategy =
                (try? holder.nativeMTPAdmission.requestStrategy(
                    loaded: holder.draftStrategy,
                    mtp: ServerRuntimeSettingsStore.snapshot().mtp
                ))
            return MTPResolutionSnapshot(
                modelName: holder.name,
                loadStatus: holder.nativeMTPStatus,
                loadReason: holder.nativeMTPReason,
                requestStrategy: Self.describeDraftStrategy(strategy),
                requestConfiguredDepth: Self.nativeMTPDepth(strategy)
            )
        }
        if let trex = LocalRuntimeBackends.trexText,
            let trexSnap = await trex.mtpResolution(modelName: name)
        {
            return trexSnap
        }
        // Single-resident fallback across both engines when exact/CI name did not match.
        if modelCache.count == 1 && trexResidentModels.isEmpty, let soleHolder = modelCache.values.first {
            let strategy =
                (try? soleHolder.nativeMTPAdmission.requestStrategy(
                    loaded: soleHolder.draftStrategy,
                    mtp: ServerRuntimeSettingsStore.snapshot().mtp
                ))
            return MTPResolutionSnapshot(
                modelName: soleHolder.name,
                loadStatus: soleHolder.nativeMTPStatus,
                loadReason: soleHolder.nativeMTPReason,
                requestStrategy: Self.describeDraftStrategy(strategy),
                requestConfiguredDepth: Self.nativeMTPDepth(strategy)
            )
        }
        if modelCache.isEmpty, let trex = LocalRuntimeBackends.trexText {
            let trexResidents = await trex.residentModelNames()
            if trexResidents.count == 1, let sole = trexResidents.first {
                return await trex.mtpResolution(modelName: sole)
            }
        }
        return nil
    }

    private nonisolated static func describeDraftStrategy(
        _ strategy: MLXLMCommon.DraftStrategy?
    ) -> String {
        switch strategy {
        case nil:
            return "none"
        case .some(.none):
            return "none"
        case .some(.nativeMTP(depth: let depth, verifierMode: _)):
            return "native_mtp:d\(depth)"
        case .some(.dspark(let path)):
            return VMLXServerRuntimeSettings.declaresHyV4FlashInlineDFly2Drafter(path)
                ? "dfly2" : "dspark"
        case .some(let strategy):
            return strategy.kindName
        }
    }

    private nonisolated static func nativeMTPDepth(
        _ strategy: MLXLMCommon.DraftStrategy?
    ) -> Int? {
        switch strategy {
        case .some(.nativeMTP(depth: let depth, verifierMode: _)):
            return depth
        default:
            return nil
        }
    }

    nonisolated static func makeTokenizerTools(
        tools: [Tool]?,
        toolChoice: ToolChoiceOption?
    ) -> [[String: any Sendable]]? {
        guard let tools, !tools.isEmpty else { return nil }
        if let toolChoice {
            switch toolChoice {
            case .none:
                return nil
            case .auto, .required:
                return tools.map { $0.toTokenizerToolSpec() }
            case .function(let target):
                // Keep the full tools array intact (matching TREX) so forcing a
                // specific tool does not rewrite the rendered tool-schema prefix
                // and bust the KV/SSD prefix cache (#3316). Still fail closed
                // (nil) when the forced tool is not present in `tools`.
                let name = target.function.name
                guard tools.contains(where: { $0.function.name == name }) else { return nil }
                return tools.map { $0.toTokenizerToolSpec() }
            }
        } else {
            return tools.map { $0.toTokenizerToolSpec() }
        }
    }

    /// When `jsonMode` is true, prepend (or augment) a system instruction
    /// telling the model to respond with a single valid JSON object.
    /// OpenAI's `response_format: {type: json_object}` semantics — local
    /// models honor it via prompt injection (vmlx does not yet ship a
    /// constraint-grammar sampler hook). Returns `messages` unchanged
    /// when `jsonMode` is false so the no-op path is free.
    nonisolated static func applyJSONMode(
        _ messages: [ChatMessage],
        jsonMode: Bool
    ) -> [ChatMessage] {
        guard jsonMode else { return messages }
        let directive = """
            You must respond with a single valid JSON object and nothing else. \
            Do not include markdown code fences, prose, or explanations — output \
            only the JSON.
            """
        var out = messages
        if let firstSystemIdx = out.firstIndex(where: { $0.role == "system" }) {
            let existing = out[firstSystemIdx].content ?? ""
            out[firstSystemIdx] = ChatMessage(
                role: "system",
                content: existing.isEmpty ? directive : existing + "\n\n" + directive,
                tool_calls: out[firstSystemIdx].tool_calls,
                tool_call_id: out[firstSystemIdx].tool_call_id
            )
        } else {
            out.insert(
                ChatMessage(role: "system", content: directive, tool_calls: nil, tool_call_id: nil),
                at: 0
            )
        }
        return out
    }

    /// Map OpenAI-format chat messages to MLX `Chat.Message`s.
    ///
    /// Assistant tool calls and tool-role responses flow through
    /// `Chat.Message.toolCalls` / `toolCallId` (vmlx ≥ a99efeb). The
    /// `DefaultMessageGenerator` emits them into the Jinja dict so every
    /// template that reads `message.tool_calls[i]` or `message.tool_call_id`
    /// — MiniMax, Llama 3.1/3.2, Qwen 2.5 Instruct, Mistral Large, canonical
    /// OpenAI — receives structured tool state instead of the old
    /// XML-in-content workaround (which raised
    /// `TemplateException: "Message has tool role, but there was no
    /// previous assistant message with a tool call!"` on MiniMax).
    nonisolated static func makeMLXChatMessages(
        _ msgs: [ChatMessage],
        trace: TTFTTrace? = nil,
        preserveStructuredToolHistory: Bool = true
    ) throws -> [MLXLMCommon.Chat.Message] {
        var out: [MLXLMCommon.Chat.Message] = []
        out.reserveCapacity(max(6, msgs.count))
        // Validate every image before audio/video extraction creates any
        // temporary files. Mixed valid/corrupt requests are all-or-error.
        let imageSources = try msgs.map { try extractImageSources(from: $0) }
        var audioMetrics = AudioMaterializationMetrics()
        for (m, images) in zip(msgs, imageSources) {
            let previousCount = out.count
            let videos = extractVideoSources(from: m)
            let audios = extractAudioSources(from: m, metrics: &audioMetrics)
            switch m.role {
            case "system", "developer":
                out.append(
                    MLXLMCommon.Chat.Message(
                        role: m.role == "developer" ? .developer : .system,
                        content: m.content ?? "",
                        images: images,
                        videos: videos,
                        audios: audios
                    )
                )
            case "user":
                out.append(
                    MLXLMCommon.Chat.Message(
                        role: .user,
                        content: m.content ?? "",
                        images: images,
                        videos: videos,
                        audios: audios
                    )
                )
            case "assistant":
                let content = m.content ?? ""
                let reasoningContent = m.reasoning_content
                let toolCalls = preserveStructuredToolHistory ? makeMLXToolCalls(m.tool_calls) : nil
                // Skip fully-empty assistant turns. Reasoning-only assistant
                // turns are NOT empty for local MLX templates: ZAYA,
                // Nemotron-H/Omni, MiniMax and DSV4 read
                // `message.reasoning_content` to reconstruct prior
                // `<think>...</think>` history on follow-ups.
                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (reasoningContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    && (toolCalls?.isEmpty ?? true)
                {
                    continue
                }
                out.append(
                    MLXLMCommon.Chat.Message(
                        role: .assistant,
                        content: content,
                        images: images,
                        videos: videos,
                        audios: audios,
                        reasoningContent: reasoningContent,
                        toolCalls: toolCalls,
                        toolCallId: nil
                    )
                )
            case "tool":
                if preserveStructuredToolHistory {
                    out.append(
                        MLXLMCommon.Chat.Message(
                            role: .tool,
                            content: m.content ?? "",
                            images: images,
                            videos: videos,
                            audios: audios,
                            toolCalls: nil,
                            toolCallId: m.tool_call_id
                        )
                    )
                } else if let content = m.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.append(
                        MLXLMCommon.Chat.Message(
                            role: .user,
                            content: "Tool result: \(content)",
                            images: images,
                            videos: videos,
                            audios: audios
                        )
                    )
                }
            default:
                out.append(
                    MLXLMCommon.Chat.Message(
                        role: .user,
                        content: m.content ?? "",
                        images: images,
                        videos: videos,
                        audios: audios
                    )
                )
            }
            if out.count > previousCount, let parts = m.contentParts,
                m.role != "tool" || preserveStructuredToolHistory {
                out[out.count - 1].contentParts = parts.map { part in
                    switch part {
                    case .text(let text): return .text(text)
                    case .imageUrl: return .image
                    case .videoUrl: return .video
                    case .audioInput: return .audio
                    }
                }
            }
        }
        if audioMetrics.inputCount > 0 {
            trace?.set("input_audio_count", audioMetrics.inputCount)
            trace?.set("input_audio_materialized_count", audioMetrics.materializedCount)
            trace?.set("input_audio_local_sample_count", audioMetrics.localSampleCount)
            trace?.set("input_audio_local_preencoded_count", audioMetrics.localPreencodedCount)
            trace?.set("input_audio_bytes", audioMetrics.byteCount)
            trace?.set("input_audio_materialize_ms", audioMetrics.materializeMs)
            trace?.mark("input_audio_materialize_done")
        }
        return out
    }

    /// Convert the OpenAI-wire `ToolCall` list (arguments: JSON string) to
    /// the vmlx `MLXLMCommon.ToolCall` list (arguments: `[String: JSONValue]`).
    /// Returns `nil` for a nil/empty input so callers can pass the result
    /// straight into `Chat.Message(toolCalls:)`.
    nonisolated private static func makeMLXToolCalls(
        _ calls: [ToolCall]?
    ) -> [MLXLMCommon.ToolCall]? {
        guard let calls, !calls.isEmpty else { return nil }
        return calls.map { tc in
            let argsData = tc.function.arguments.data(using: .utf8) ?? Data()
            let args: [String: MLXLMCommon.JSONValue] =
                (try? JSONDecoder().decode(
                    [String: MLXLMCommon.JSONValue].self,
                    from: argsData
                )) ?? [:]
            return MLXLMCommon.ToolCall(
                id: tc.id,
                function: .init(
                    name: tc.function.name,
                    arguments: args,
                    rawArgumentsJSON: tc.function.arguments
                )
            )
        }
    }

    struct ImageInputError: Error, LocalizedError, Sendable {
        let imageIndex: Int
        let reason: String

        var errorDescription: String? {
            "Image \(imageIndex + 1) could not be read: \(reason) Reattach the original image and try again."
        }
    }

    nonisolated private static func extractImageSources(
        from message: ChatMessage
    ) throws -> [MLXLMCommon.UserInput.Image] {
        let imageUrls = message.imageUrls
        guard !imageUrls.isEmpty else { return [] }

        var sources: [MLXLMCommon.UserInput.Image] = []
        for (index, urlString) in imageUrls.enumerated() {
            if urlString.prefix(5).lowercased() == "data:" {
                guard let commaIndex = urlString.firstIndex(of: ","),
                    urlString[..<commaIndex].lowercased().hasPrefix("data:image/"),
                    urlString[..<commaIndex].lowercased().hasSuffix(";base64")
                else {
                    throw ImageInputError(imageIndex: index, reason: "invalid image data URL.")
                }
                let base64String = String(urlString[urlString.index(after: commaIndex)...])
                guard let imageData = Data(base64Encoded: base64String), !imageData.isEmpty else {
                    throw ImageInputError(imageIndex: index, reason: "invalid or empty base64 image data.")
                }
                guard let ciImage = CIImage(data: imageData),
                    !ciImage.extent.isEmpty, !ciImage.extent.isInfinite
                else {
                    throw ImageInputError(imageIndex: index, reason: "the image format is unsupported or its data is corrupt.")
                }
                if PrefillDebugLog.shared.isEnabled {
                    // Identifies the bytes each turn hands the processor, next to the engine's
                    // per-component media salt trace.
                    let digest = SHA256.hash(data: imageData).prefix(6).map { String(format: "%02x", $0) }.joined()
                    PrefillDebugLog.shared.log(
                        "     IMAGE-SOURCE index=\(index) bytes=\(imageData.count) sha=\(digest) "
                            + "extent=\(ciImage.extent) colorSpace=\(ciImage.colorSpace?.name.map { $0 as String } ?? "nil")")
                }
                sources.append(.ciImage(ciImage))
            } else if let url = URL(string: urlString), url.scheme != nil {
                sources.append(.url(url))
            } else {
                throw ImageInputError(imageIndex: index, reason: "invalid image URL.")
            }
        }
        return sources
    }

    /// Extract `[UserInput.Video]` from `video_url` content parts. Mirrors
    /// `extractImageSources` — `data:` URLs are written to a temp file so
    /// AVAsset can decode them; `http(s):` URLs go through directly. The
    /// vmlx side (`NemotronHOmniProcessor.prepare()`) extracts frames via
    /// `nemotronOmniExtractVideoFrames` regardless of source shape.
    nonisolated private static func extractVideoSources(
        from message: ChatMessage
    ) -> [MLXLMCommon.UserInput.Video] {
        let urls = message.videoUrls
        guard !urls.isEmpty else { return [] }

        var sources: [MLXLMCommon.UserInput.Video] = []
        for urlString in urls {
            if urlString.hasPrefix("data:video/") {
                // data:video/<container>;base64,<bytes>
                if let url = materializeMediaDataUrl(urlString, defaultExtension: "mp4") {
                    sources.append(.url(url))
                }
            } else if let url = URL(string: urlString) {
                sources.append(.url(url))
            }
        }
        return sources
    }

    /// Extract `[UserInput.Audio]` from `input_audio` content parts. The
    /// OpenAI wire shape is `{data: <base64>, format: "wav"|"mp3"|...}`. Valid
    /// WAV payloads decode directly to PCM samples so the Nemotron Omni adapter
    /// can pre-encode without a temp-file re-decode. Other supported containers
    /// still materialize to a temp file and let vmlx's AVAudioConverter path
    /// handle codec-specific decoding. Live in-app voice may also carry local
    /// PCM samples aligned to the same audio part, in which case we hand those
    /// samples directly to vmlx and keep the encoded bytes only as the portable
    /// history/fallback representation.
    private struct AudioMaterializationMetrics {
        var inputCount = 0
        var localSampleCount = 0
        var localPreencodedCount = 0
        var materializedCount = 0
        var byteCount = 0
        var materializeMs = 0
    }

    nonisolated private static func extractAudioSources(
        from message: ChatMessage,
        metrics: inout AudioMaterializationMetrics
    ) -> [MLXLMCommon.UserInput.Audio] {
        let inputs = message.audioInputsWithLocalSamples
        guard !inputs.isEmpty else { return [] }

        var sources: [MLXLMCommon.UserInput.Audio] = []
        let startedAt = CFAbsoluteTimeGetCurrent()
        metrics.inputCount += inputs.count
        for (data, format, localSamples) in inputs {
            if let localSamples {
                if let attachmentId = localSamples.preencodedAttachmentId,
                    let preencoded = LiveVoiceAudioInputRegistry.shared.freshPreencodedAudio(
                        for: attachmentId,
                        sourceSampleCount: localSamples.samples.count,
                        sampleRate: localSamples.sampleRate
                    )
                {
                    metrics.localPreencodedCount += 1
                    sources.append(preencoded)
                    continue
                }

                metrics.localSampleCount += 1
                sources.append(.samples(localSamples.samples, sampleRate: localSamples.sampleRate))
                continue
            }

            if let bytes = Data(base64Encoded: data),
                let decoded = decodeWAVAudioSamples(bytes)
            {
                metrics.localSampleCount += 1
                metrics.byteCount += decoded.byteCount
                sources.append(.samples(decoded.samples, sampleRate: decoded.sampleRate))
                continue
            }

            let ext = format.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            let fallbackExtension = ext.isEmpty ? "wav" : ext
            // Synthesize a `data:audio/<format>;base64,<data>` URL so we can
            // reuse the same materializer the video path uses. The audio data
            // comes in as a bare base64 string from `input_audio.data`, not a
            // data URL — wrap it before handing off so the helper's data-URL
            // parsing applies uniformly.
            let dataUrl = "data:audio/\(fallbackExtension);base64,\(data)"
            if let file = materializeMediaDataUrlResult(dataUrl, defaultExtension: fallbackExtension) {
                metrics.materializedCount += 1
                metrics.byteCount += file.byteCount
                sources.append(.url(file.url))
            }
        }
        metrics.materializeMs += Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        return sources
    }

    private struct DecodedAudioSamples {
        let samples: [Float]
        let sampleRate: Int
        let byteCount: Int
    }

    nonisolated private static func decodeWAVAudioSamples(_ bytes: Data) -> DecodedAudioSamples? {
        guard bytes.count >= 44 else { return nil }
        guard ascii(bytes, offset: 0, count: 4) == "RIFF",
            ascii(bytes, offset: 8, count: 4) == "WAVE"
        else { return nil }

        var offset = 12
        var audioFormat: UInt16?
        var channelCount: UInt16?
        var sampleRate: Int?
        var blockAlign: UInt16?
        var bitsPerSample: UInt16?
        var dataRange: Range<Int>?

        while offset + 8 <= bytes.count {
            guard let chunkId = ascii(bytes, offset: offset, count: 4),
                let chunkSize = readUInt32LE(bytes, offset: offset + 4)
            else { return nil }

            let chunkStart = offset + 8
            let chunkEnd = chunkStart + Int(chunkSize)
            guard chunkEnd <= bytes.count else { return nil }

            switch chunkId {
            case "fmt ":
                guard chunkSize >= 16,
                    let format = readUInt16LE(bytes, offset: chunkStart),
                    let channels = readUInt16LE(bytes, offset: chunkStart + 2),
                    let rate = readUInt32LE(bytes, offset: chunkStart + 4),
                    let align = readUInt16LE(bytes, offset: chunkStart + 12),
                    let bits = readUInt16LE(bytes, offset: chunkStart + 14)
                else { return nil }
                audioFormat = format
                if format == 0xFFFE, chunkSize >= 40,
                    let subformat = readUInt16LE(bytes, offset: chunkStart + 24)
                {
                    audioFormat = subformat
                }
                channelCount = channels
                sampleRate = Int(rate)
                blockAlign = align
                bitsPerSample = bits

            case "data":
                dataRange = chunkStart ..< chunkEnd

            default:
                break
            }

            offset = chunkEnd + (Int(chunkSize) & 1)
        }

        guard let format = audioFormat,
            let channels = channelCount,
            let rate = sampleRate,
            let align = blockAlign,
            let bits = bitsPerSample,
            let range = dataRange,
            channels > 0,
            rate > 0,
            align > 0
        else { return nil }

        let channelTotal = Int(channels)
        let bytesPerSample = Int(bits / 8)
        guard bytesPerSample > 0, Int(align) >= channelTotal * bytesPerSample else { return nil }
        guard format == 1 || format == 3 else { return nil }
        if format == 3 {
            guard bits == 32 else { return nil }
        } else {
            guard bits == 8 || bits == 16 || bits == 24 || bits == 32 else { return nil }
        }

        let frameStride = Int(align)
        let frameCount = range.count / frameStride
        guard frameCount > 0 else { return nil }

        var samples: [Float] = []
        samples.reserveCapacity(frameCount)
        for frame in 0 ..< frameCount {
            let frameOffset = range.lowerBound + frame * frameStride
            var mixed = Float(0)
            for channel in 0 ..< channelTotal {
                let sampleOffset = frameOffset + channel * bytesPerSample
                guard let sample = decodeWAVSample(bytes, offset: sampleOffset, format: format, bits: bits)
                else { return nil }
                mixed += sample
            }
            samples.append(mixed / Float(channelTotal))
        }

        return DecodedAudioSamples(samples: samples, sampleRate: rate, byteCount: bytes.count)
    }

    nonisolated private static func decodeWAVSample(
        _ bytes: Data,
        offset: Int,
        format: UInt16,
        bits: UInt16
    ) -> Float? {
        switch (format, bits) {
        case (1, 8):
            guard offset < bytes.count else { return nil }
            return max(-1, min(1, (Float(bytes[offset]) - 128.0) / 127.0))
        case (1, 16):
            guard let raw = readUInt16LE(bytes, offset: offset) else { return nil }
            return max(-1, min(1, Float(Int16(bitPattern: raw)) / Float(Int16.max)))
        case (1, 24):
            guard let raw = readInt24LE(bytes, offset: offset) else { return nil }
            return max(-1, min(1, Float(raw) / 8_388_607.0))
        case (1, 32):
            guard let raw = readUInt32LE(bytes, offset: offset) else { return nil }
            return max(-1, min(1, Float(Int32(bitPattern: raw)) / Float(Int32.max)))
        case (3, 32):
            guard let raw = readUInt32LE(bytes, offset: offset) else { return nil }
            return Float(bitPattern: raw)
        default:
            return nil
        }
    }

    nonisolated private static func ascii(_ bytes: Data, offset: Int, count: Int) -> String? {
        guard offset >= 0, count >= 0, offset + count <= bytes.count else { return nil }
        return String(data: bytes[offset ..< offset + count], encoding: .ascii)
    }

    nonisolated private static func readUInt16LE(_ bytes: Data, offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    nonisolated private static func readUInt32LE(_ bytes: Data, offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    nonisolated private static func readInt24LE(_ bytes: Data, offset: Int) -> Int32? {
        guard offset >= 0, offset + 3 <= bytes.count else { return nil }
        var raw =
            Int32(bytes[offset])
            | (Int32(bytes[offset + 1]) << 8)
            | (Int32(bytes[offset + 2]) << 16)
        if (raw & 0x0080_0000) != 0 {
            raw |= ~0x00FF_FFFF
        }
        return raw
    }

    /// Decode a `data:<mediatype>;base64,<bytes>` URL into a temp file URL with
    /// an extension reflecting the mediatype. Returns `nil` on parse / decode
    /// failure.
    ///
    /// Lifecycle: temp files live in `FileManager.default.temporaryDirectory`
    /// and are not actively cleaned up here. macOS evicts the system temp dir
    /// on its own schedule (`/private/var/folders/.../T/` rotates per session
    /// and on reboot). Per-request cleanup would require threading a teardown
    /// hook through the generation lifecycle, which is more complexity than
    /// it's worth for what amounts to short-lived audio/video bytes.
    nonisolated private static func materializeMediaDataUrl(
        _ urlString: String,
        defaultExtension: String
    ) -> URL? {
        materializeMediaDataUrlResult(urlString, defaultExtension: defaultExtension)?.url
    }

    private struct MaterializedMediaFile {
        let url: URL
        let byteCount: Int
    }

    nonisolated private static func materializeMediaDataUrlResult(
        _ urlString: String,
        defaultExtension: String
    ) -> MaterializedMediaFile? {
        // Expect `data:<mediatype>[;base64],<payload>`. Pull the mediatype
        // subtype as the file extension when available so AVFoundation /
        // AVAudioConverter's extension-keyed dispatch picks the right decoder.
        guard urlString.hasPrefix("data:") else { return nil }
        guard let commaIndex = urlString.firstIndex(of: ",") else { return nil }
        let header = String(urlString[urlString.index(urlString.startIndex, offsetBy: 5) ..< commaIndex])
        let payload = String(urlString[urlString.index(after: commaIndex)...])
        guard let bytes = Data(base64Encoded: payload) else { return nil }

        // Header looks like `audio/wav;base64` or `video/mp4`. Take the part
        // after the slash, before any `;`.
        var ext = defaultExtension
        let lowerHeader = header.lowercased()
        let isAudioMime = lowerHeader.hasPrefix("audio/")
        let isVideoMime = lowerHeader.hasPrefix("video/")
        if let slash = header.firstIndex(of: "/") {
            let afterSlash = header[header.index(after: slash)...]
            if let semi = afterSlash.firstIndex(of: ";") {
                ext = String(afterSlash[..<semi]).lowercased()
            } else {
                ext = String(afterSlash).lowercased()
            }
            // Coerce audio mediatypes to the canonical extensions vmlx's
            // AVAudioConverter recognizes. Guarded on `audio/` mime so a
            // `data:video/mp4` URL keeps `.mp4` and isn't downgraded to the
            // audio-only `.m4a` extension that the previous unconditional
            // table produced.
            if isAudioMime {
                switch ext {
                case "x-wav", "wave": ext = "wav"
                case "mpeg", "mp3", "x-mpeg": ext = "mp3"
                case "x-m4a", "mp4": ext = "m4a"
                default: break
                }
            }
            if isVideoMime {
                switch ext {
                case "quicktime", "x-quicktime", "qt": ext = "mov"
                default: break
                }
            }
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        do {
            try bytes.write(to: tmp, options: .atomic)
            return MaterializedMediaFile(url: tmp, byteCount: bytes.count)
        } catch {
            return nil
        }
    }

    private static func computeWeightsSizeBytes(at url: URL, modelName: String? = nil) -> Int64 {
        let fm = FileManager.default

        // Standalone `.gguf` checkpoint file (single-file bundle).
        if url.pathExtension.lowercased() == "gguf",
            let attrs = try? fm.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? NSNumber,
            size.int64Value > 0
        {
            return size.int64Value
        }

        if let knownSize = Self.knownMiMoOrN2JANGTQWeightsSizeBytes(modelName: modelName),
            fm.fileExists(atPath: url.appendingPathComponent("jangtq_runtime.safetensors").path)
        {
            return knownSize
        }

        for indexName in [
            "model.safetensors.index.json",
            "pytorch_model.safetensors.index.json",
        ] {
            let indexURL = url.appendingPathComponent(indexName)
            guard fm.fileExists(atPath: indexURL.path),
                let data = try? Data(contentsOf: indexURL),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let metadata = object["metadata"] as? [String: Any]
            else { continue }

            if let totalSize = Self.int64Value(metadata["total_size"]), totalSize > 0 {
                return totalSize
            }
        }

        let directWeightNames = [
            "model.safetensors",
            "weights.safetensors",
            "model-00001-of-00001.safetensors",
            "weights-00001-of-00001.safetensors",
        ]
        for name in directWeightNames {
            let path = url.appendingPathComponent(name).path
            guard fm.fileExists(atPath: path) else { continue }
            if let attrs = try? fm.attributesOfItem(atPath: path),
                let size = attrs[.size] as? NSNumber
            {
                return size.int64Value
            }
        }

        var total: Int64 = 0
        for shardCount in 2 ... 256 {
            var foundAny = false
            var candidateTotal: Int64 = 0
            for index in 1 ... shardCount {
                let name = String(format: "model-%05d-of-%05d.safetensors", index, shardCount)
                let path = url.appendingPathComponent(name).path
                guard fm.fileExists(atPath: path) else {
                    candidateTotal = 0
                    break
                }
                foundAny = true
                if let attrs = try? fm.attributesOfItem(atPath: path),
                    let size = attrs[.size] as? NSNumber
                {
                    candidateTotal += size.int64Value
                }
            }
            if foundAny, candidateTotal > 0 {
                total = candidateTotal
                break
            }
        }
        if total == 0,
            let entries = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        {
            for fileURL in entries
            where fileURL.pathExtension.lowercased() == "safetensors"
                || fileURL.pathExtension.lowercased() == "gguf"
            {
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                    let size = attrs[.size] as? NSNumber
                {
                    total += size.int64Value
                }
            }
        }
        return total
    }

    /// Internal test shim exposing `computeWeightsSizeBytes` without altering its
    /// `private` visibility checked by `RuntimePolicySourceTests`.
    nonisolated static func measureWeightsSizeBytesForTests(at url: URL, modelName: String? = nil) -> Int64 {
        computeWeightsSizeBytes(at: url, modelName: modelName)
    }

    private static func knownMiMoOrN2JANGTQWeightsSizeBytes(modelName: String?) -> Int64? {
        guard let modelName else { return nil }
        let normalized =
            modelName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard normalized.contains("jangtq") else { return nil }
        if normalized.contains("mimo-v2.5") {
            return 83_308_734_780
        }
        if normalized.contains("nex-n2-pro") {
            return 108_459_132_884
        }
        return nil
    }

    /// Weights the load must hold resident: the on-disk total minus SSD-resident tables (the Qwen4Exp n-gram
    /// table is read from SSD on demand, never loaded — `ModelSSDResidency`). Same rule as the catalog verdict.
    static func residentWeightBytes(rawWeightsBytes: Int64, modelDirectory: URL?) -> Int64 {
        guard rawWeightsBytes > 0, let modelDirectory,
            let ssd = ModelSSDResidency.localSSDResidentBytes(at: modelDirectory), ssd > 0, ssd < rawWeightsBytes
        else { return rawWeightsBytes }
        return rawWeightsBytes - ssd
    }

    /// Compute-weight accounting shared by load, UI projection, and child admission.
    ///
    /// Mapped routed pages
    /// can be reclaimed by macOS, but that is not evidence that only 30% of
    /// their weights need a working-set budget. Count every compute weight,
    /// regardless of quantization name or mmap/materialized storage. Only
    /// model-owned SSD tables are excluded by the validated header contract.
    /// This is an admission estimate, not a measurement of phys_footprint.
    static func effectiveLoadFootprintBytes(
        rawWeightsBytes: Int64,
        modelDirectory: URL?,
        modelName: String? = nil
    ) -> Int64 {
        residentWeightBytes(rawWeightsBytes: rawWeightsBytes, modelDirectory: modelDirectory)
    }

    /// Verify every weight shard referenced by a `*.safetensors.index.json`
    /// manifest is present on disk before load. Sharded bundles list each
    /// tensor's owning file in the manifest's `weight_map`; if any referenced
    /// shard is missing, vmlx aborts the process on the first forward pass.
    /// Single-file bundles (no manifest) are a no-op here — the one-file
    /// `isDownloaded` check already covers them.
    static func verifyShardManifest(at directory: URL, name: String) throws {
        let fm = FileManager.default
        let commonIndexNames = [
            "model.safetensors.index.json",
            "pytorch_model.safetensors.index.json",
        ]
        let knownIndexURL =
            commonIndexNames
            .map { directory.appendingPathComponent($0) }
            .first { fm.fileExists(atPath: $0.path) }
        if knownIndexURL != nil {
            // Do not read or enumerate the manifest in the launch preflight:
            // large external APFS model volumes can block reads here before
            // vMLX gets a chance to memory-map the real weights.
            return
        }
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let scannedIndexURL = names.first {
            !$0.hasPrefix(".") && $0.hasSuffix(".safetensors.index.json")
        }.map { directory.appendingPathComponent($0) }
        // No manifest → not a sharded bundle; nothing to cross-check.
        guard let indexURL = scannedIndexURL else { return }

        guard
            let data = try? Data(contentsOf: indexURL),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let weightMap = obj["weight_map"] as? [String: String]
        else {
            throw NSError(
                domain: "ModelRuntime",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Model \(name) has an unreadable shard manifest (\(indexURL.lastPathComponent)). Re-download to repair."
                ]
            )
        }

        let referencedShards = Set(weightMap.values)
        let missing = referencedShards.sorted().filter {
            !fm.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            let sample = missing.prefix(3).joined(separator: ", ")
            throw NSError(
                domain: "ModelRuntime",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Model \(name) is incomplete: \(missing.count) of \(referencedShards.count) weight shard(s) missing (e.g. \(sample)). Re-download to repair."
                ]
            )
        }
    }

    private static func findLocalDirectory(forModelId id: String) -> URL? {
        if let dir = resolveLocalModelDirectory(
            forModelId: id,
            in: DirectoryPickerService.effectiveModelsDirectory()
        ) {
            return dir
        }
        // Fall back to externally-discovered bundles (HF cache, LM Studio)
        // that live outside the models directory.
        return ExternalModelLocator.path(forId: id)
    }

    /// Preflight check for JANGTQ-routed models. Reads `jang_config.json`
    /// and validates the bundle's `weight_format` stamp against the presence
    /// of the `jangtq_runtime.safetensors` sidecar. Throws a clear error
    /// on either mismatch (forward or inverse) so callers see a message
    /// instead of waiting for vmlx to report the same problem 60+ shards
    /// later — or worse, hitting an unhandled-keys runtime crash.
    ///
    /// Two failure modes detected:
    ///
    /// 1. **Forward mismatch**: `weight_format == "mxtq"` declared but the
    ///    sidecar is absent. vmlx's `LLMModelFactory.dispatchDeepseekV4`
    ///    routes to the JANGTQ class purely on the stamp, then
    ///    `TurboQuantSwitchLinear.callAsFunction` `fatalError`s on the first
    ///    forward pass when the runtime cache is empty. (As of
    ///    `vmlx-swift 9e647a6` vmlx fails-fast with an NSError at load
    ///    time instead of aborting, but defense-in-depth costs nothing.)
    ///
    /// 2. **Inverse mismatch (mislabeled bundle)**: sidecar IS present but
    ///    `weight_format != "mxtq"` (typically stamped `"bf16"` from a
    ///    quantization pipeline that forgot to update the label after
    ///    swapping in TurboQuant codebooks). vmlx's factory then dispatches
    ///    to the BASE `DeepseekV4Model` / `MiniMaxModel` / etc. class, hits
    ///    the `tq_norms` / `tq_packed` keys in the safetensors, and the
    ///    parameter loader throws `Unhandled keys [...]`. Confirmed in the
    ///    wild on early DSV4-Flash JANGTQ bundles (live-repro 2026-04-25).
    ///    The vmlx integration doc explicitly notes this case via the
    ///    `DSV4_FORCE_JANGTQ=1` env-var workaround. Throwing here gives the
    ///    user a remediation step (patch `weight_format` to `"mxtq"` or
    ///    re-download from a corrected source) before vmlx loads any shards.
    ///
    /// Exposed at module scope for unit testing (same pattern as
    /// `resolveLocalModelDirectory`).
    static func validateJANGTQSidecarIfRequired(at directory: URL, name: String) throws {
        let jangConfigURL = directory.appendingPathComponent("jang_config.json")
        // Non-JANG models have no jang_config.json — nothing to validate.
        guard FileManager.default.fileExists(atPath: jangConfigURL.path) else { return }

        // Read only routing stamps; ignore all other fields so format drift
        // (new fields, missing optionals) doesn't break the preflight.
        struct JangConfigProbe: Decodable {
            let weight_format: String?
            let format: String?
        }
        guard let data = try? Data(contentsOf: jangConfigURL),
            let probe = try? JSONDecoder().decode(JangConfigProbe.self, from: data)
        else {
            return
        }

        let sidecarURL = directory.appendingPathComponent("jangtq_runtime.safetensors")
        let sidecarPresent = FileManager.default.fileExists(atPath: sidecarURL.path)
        // Normalize stamp comparison: pipelines/users have shipped `MXTQ`,
        // ` mxtq `, and `Mxtq` in jang_config.json over time. We treat all
        // of those as the same canonical declaration so the JANGTQ family
        // (Qwen / MiniMax / DSV4 / Nemotron / Mistral 3 / Laguna / etc.)
        // never silently slips past the preflight just because of casing.
        let normalizedStamp = (probe.weight_format ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isMxtq = normalizedStamp == "mxtq"
        let normalizedFormat = (probe.format ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let declaresJANGTQFormat = normalizedFormat == "jangtq"

        // Forward mismatch: declared JANGTQ, sidecar missing.
        if isMxtq && !sidecarPresent {
            throw NSError(
                domain: "ModelRuntime",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Model '\(name)' declares JANGTQ (weight_format: \"mxtq\") but is missing "
                        + "required sidecar file 'jangtq_runtime.safetensors'. "
                        + "Re-download the full model or obtain the sidecar from the original publisher."
                ]
            )
        }

        // Inverse mismatch: sidecar present but stamp says non-JANGTQ. The
        // safetensors carry `tq_norms` / `tq_packed` keys vmlx's base class
        // can't decode → "Unhandled keys" runtime error. Catch it here.
        if sidecarPresent && !isMxtq && !declaresJANGTQFormat {
            let actualStamp = (probe.weight_format?.isEmpty == false) ? probe.weight_format! : "absent"
            throw NSError(
                domain: "ModelRuntime",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Model '\(name)' ships the JANGTQ runtime sidecar "
                        + "('jangtq_runtime.safetensors') but its jang_config.json "
                        + "declares weight_format: \"\(actualStamp)\". This is a mislabeled "
                        + "bundle — the safetensors carry TurboQuant tensors (tq_norms / "
                        + "tq_packed) that vmlx's base model class cannot decode. "
                        + "Fix: set weight_format to \"mxtq\" in jang_config.json, "
                        + "or re-download from a corrected source."
                ]
            )
        }
    }

    /// osaurus#2633 — read-only. Until 2026-09 this preflight ADDED
    /// `quantization.multimodal = "fp16_passthrough_embedders_early_fusion"` to a
    /// Gemma-4 audio bundle's config.json and re-serialized the whole file, so
    /// every integral double lost its `.0` (`10000000000.0` → `10000000000`),
    /// keys were re-sorted, and the bundle no longer matched the Hub. Its
    /// "JANG/affine" arm also matched the ordinary mlx_lm
    /// `quantization.mode == "affine"` stamp, so every plain 4-bit Gemma-4 audio
    /// conversion was rewritten on its first load.
    ///
    /// This preflight no longer rewrites config.json: it only reports a missing
    /// stamp and returns whether one is missing. As of this change no Swift code
    /// reads the key — osaurus does not, and vmlx-swift's quantization override
    /// decoder (`BaseConfiguration`, `isScalarMetadata`) skips a string value —
    /// and the jang converter stamps the flag at conversion time. Whether audio
    /// on an unstamped JANG bundle differs with or without the stamp has not
    /// been re-measured here.
    ///
    /// This prevents future rewrites. A config.json that an earlier build
    /// already rewrote is not repaired; re-download it from the source.
    ///
    /// Returns true when the bundle is a Gemma-4 JANG/affine audio bundle
    /// without the stamp — the exact set the old code rewrote.
    @discardableResult
    static func noteGemma4AudioBundleMissingMultimodalStamp(at directory: URL, name: String) -> Bool {
        let configURL = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }

        let modelType = (json["model_type"] as? String)?.lowercased() ?? ""
        guard modelType.hasPrefix("gemma4") else { return false }

        let weightFormat = (json["weight_format"] as? String)?.lowercased() ?? ""
        let quantization = json["quantization"] as? [String: Any] ?? [:]
        let quantMode = (quantization["mode"] as? String)?.lowercased() ?? ""
        let isJangAffine =
            weightFormat.contains("jang") || weightFormat.contains("affine")
            || quantMode == "affine"
        guard isJangAffine else { return false }

        if let existing = quantization["multimodal"], !(existing is NSNull) { return false }

        let indexURL = directory.appendingPathComponent("model.safetensors.index.json")
        guard let indexData = try? Data(contentsOf: indexURL, options: .mappedIfSafe),
            indexData.range(of: Data("embed_audio.embedding_projection".utf8)) != nil
        else { return false }

        genLog.info(
            "Gemma-4 audio bundle has no quantization.multimodal stamp; config.json left untouched (osaurus#2633) model=\(name, privacy: .public)"
        )
        return true
    }

    private static func readJSONObject(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let int = value as? Int { return Int64(int) }
        if let int64 = value as? Int64 { return int64 }
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    /// Async wrapper around `validateJANGTQSidecarIfRequired` that, on a
    /// "missing sidecar but stamp says JANGTQ" failure (and ONLY that
    /// specific failure), tries once to download
    /// `jangtq_runtime.safetensors` from the model's Hugging Face repo and
    /// then re-runs the sync validator. Any other failure mode (inverse
    /// mismatch, malformed jang_config, etc.) propagates immediately
    /// untouched — the auto-fetch never speculatively fires.
    ///
    /// The remote URL is built dynamically from `modelId` using the same
    /// `<repo>/resolve/main/<path>` shape the rest of the download stack
    /// uses; a flat-layout id (no `/` in it) cannot be mapped back to an
    /// HF repo and skips the fetch entirely, surfacing the original error.
    static func ensureJANGTQSidecar(at directory: URL, modelId: String, name: String) async throws {
        if Self.isStepJANGTQName(modelId) || Self.isStepJANGTQName(name) {
            let sidecarURL = directory.appendingPathComponent("jangtq_runtime.safetensors")
            guard FileManager.default.fileExists(atPath: sidecarURL.path) else {
                throw NSError(
                    domain: "ModelRuntime",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Model '\(name)' is a Step 3.7 JANGTQ bundle but is missing "
                            + "required sidecar file 'jangtq_runtime.safetensors'. "
                            + "Re-download the full model or obtain the sidecar from the original publisher."
                    ]
                )
            }
            return
        }
        if Self.isMiMoOrN2JANGTQName(modelId) || Self.isMiMoOrN2JANGTQName(name) {
            let sidecarURL = directory.appendingPathComponent("jangtq_runtime.safetensors")
            guard FileManager.default.fileExists(atPath: sidecarURL.path) else {
                throw NSError(
                    domain: "ModelRuntime",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Model '\(name)' is a MiMo/N2 JANGTQ bundle but is missing "
                            + "required sidecar file 'jangtq_runtime.safetensors'. "
                            + "Re-download the full model or obtain the sidecar from the original publisher."
                    ]
                )
            }
            // MiMo/N2 JANGTQ bundle validation is owned by the pinned vMLX
            // runtime. Avoid a synchronous Foundation read of `jang_config.json`
            // on large or symlinked external app bundles before vMLX can load.
            return
        }

        do {
            try validateJANGTQSidecarIfRequired(at: directory, name: name)
            return
        } catch let error as NSError
            where error.domain == "ModelRuntime" && error.code == 2
        {
            // Forward mismatch: stamp says mxtq, sidecar missing. Try one HF fetch.
            // Build the candidate id list: canonical `<org>/<repo>` first,
            // then — for flat-layout local ids that aren't directly mappable
            // to a single HF repo — known JANGTQ publisher orgs as fallbacks.
            let candidates = jangtqHFRepoCandidates(for: modelId)
            guard !candidates.isEmpty else {
                throw error
            }

            let dest = directory.appendingPathComponent("jangtq_runtime.safetensors")

            var lastFetchError: Error?
            var lastTriedRepo: String?
            for repoId in candidates {
                guard
                    let url = ModelDownloadService.resolveURL(
                        repoId: repoId,
                        path: "jangtq_runtime.safetensors"
                    ),
                    let scheme = url.scheme, scheme == "https",
                    url.host == "huggingface.co"
                else { continue }

                lastTriedRepo = repoId
                do {
                    try await Self.fetchSidecar(from: url, to: dest)
                    // Confirm the freshly-downloaded file actually satisfies
                    // the check before declaring success — guards against a
                    // mirror that returns a stub.
                    try validateJANGTQSidecarIfRequired(at: directory, name: name)
                    return
                } catch {
                    lastFetchError = error
                    // Try next candidate.
                    continue
                }
            }

            // All candidates exhausted — surface the last error wrapped so the
            // UI can distinguish "we tried, none worked" from "we never tried".
            let triedList = candidates.joined(separator: ", ")
            let detail = lastFetchError.map { $0.localizedDescription } ?? "no candidate URL was reachable"
            throw NSError(
                domain: "ModelRuntime",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Model '\(name)' is missing 'jangtq_runtime.safetensors' "
                        + "and we could not auto-fetch it. Tried: \(triedList). "
                        + "Last error from huggingface.co/\(lastTriedRepo ?? "?"): \(detail). "
                        + "Re-download the full model or place the sidecar next "
                        + "to the safetensors manually."
                ]
            )
        }
    }

    /// Preflight validation for DeepSeek-V4.1 bundles with disk-backed Engram
    /// tables (`model_type == "deepseek_v41"` and non-empty `engram_layer_ids`).
    /// Mirrors `EngramV41.resolve(modelDirectory:)` in vmlx-swift so a partial
    /// download (missing `engram/` shards or `engram_aux.safetensors`) fails
    /// fast with a clear message pointing the user to Repair/re-download.
    static func validateEngramAssetsIfRequired(at directory: URL, name: String) throws {
        let fm = FileManager.default
        let configURL = directory.appendingPathComponent("config.json")
        guard let configData = try? Data(contentsOf: configURL),
            let configObj = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
            let modelType = configObj["model_type"] as? String,
            modelType == "deepseek_v41"
        else { return }

        let textConfig = configObj["text_config"] as? [String: Any]
        let layerIds =
            (textConfig?["engram_layer_ids"] as? [Any])
            ?? (configObj["engram_layer_ids"] as? [Any])
            ?? []
        guard !layerIds.isEmpty else { return }

        func runtimeEngramDir(_ filename: String) -> String? {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(filename)),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let runtime = obj["runtime"] as? [String: Any],
                let dir = runtime["engram_dir"] as? String, !dir.isEmpty
            else { return nil }
            return dir
        }

        let relDir = runtimeEngramDir("config.json") ?? runtimeEngramDir("jang_config.json") ?? "engram"
        let engramDir = relDir.hasPrefix("/")
            ? URL(fileURLWithPath: relDir)
            : directory.appendingPathComponent(relDir)

        let rootAux = directory.appendingPathComponent("engram_aux.safetensors")
        let innerAux = engramDir.appendingPathComponent("engram_aux.safetensors")
        let hasAux = fm.fileExists(atPath: rootAux.path) || fm.fileExists(atPath: innerAux.path)

        var isDir: ObjCBool = false
        let hasDir = fm.fileExists(atPath: engramDir.path, isDirectory: &isDir) && isDir.boolValue
        var missingShards: [String] = []
        var hasAnyShard = false

        if hasDir {
            let idxURL = engramDir.appendingPathComponent("engram.safetensors.index.json")
            if let idxData = try? Data(contentsOf: idxURL),
                let idxObj = try? JSONSerialization.jsonObject(with: idxData) as? [String: Any],
                let weightMap = idxObj["weight_map"] as? [String: String]
            {
                let referenced = Set(weightMap.values).sorted()
                missingShards = referenced.filter {
                    !fm.fileExists(atPath: engramDir.appendingPathComponent($0).path)
                }
                hasAnyShard = !referenced.isEmpty && missingShards.isEmpty
            } else {
                let contents = (try? fm.contentsOfDirectory(atPath: engramDir.path)) ?? []
                hasAnyShard = contents.contains {
                    !$0.hasPrefix(".") && $0.hasSuffix(".safetensors") && $0 != "engram_aux.safetensors"
                }
            }
        }

        if hasAux && hasDir && hasAnyShard && missingShards.isEmpty {
            return
        }

        var missingParts: [String] = []
        if !hasAux { missingParts.append("engram_aux.safetensors") }
        if !hasDir {
            missingParts.append("\(relDir)/ directory")
        } else if !missingShards.isEmpty {
            let sample = missingShards.prefix(3).map { "\(relDir)/\($0)" }.joined(separator: ", ")
            missingParts.append("\(missingShards.count) Engram shard(s) (e.g. \(sample))")
        } else if !hasAnyShard {
            missingParts.append("\(relDir)/*.safetensors table shards")
        }

        let code = (!hasAux && hasDir && hasAnyShard && missingShards.isEmpty) ? 5 : 6
        throw NSError(
            domain: "ModelRuntime",
            code: code,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Model '\(name)' is incomplete: missing required Engram assets (\(missingParts.joined(separator: ", "))). "
                    + "Open Models and click Repair (or re-download the complete model bundle including the '\(relDir)/' folder)."
            ]
        )
    }

    /// Runs `validateEngramAssetsIfRequired`, and if only the small
    /// `engram_aux.safetensors` sidecar (~518 KB) is missing while the large
    /// `engram/` shards are already on disk, attempts one HF fetch before failing.
    static func ensureEngramAssets(at directory: URL, modelId: String, name: String) async throws {
        do {
            try validateEngramAssetsIfRequired(at: directory, name: name)
            return
        } catch let error as NSError
            where error.domain == "ModelRuntime" && error.code == 5
        {
            let candidates = jangtqHFRepoCandidates(for: modelId)
            guard !candidates.isEmpty else { throw error }
            let dest = directory.appendingPathComponent("engram_aux.safetensors")
            for repoId in candidates {
                guard
                    let url = ModelDownloadService.resolveURL(
                        repoId: repoId,
                        path: "engram_aux.safetensors"
                    ),
                    url.scheme == "https",
                    url.host == "huggingface.co"
                else { continue }
                do {
                    try await Self.fetchSidecar(from: url, to: dest)
                    try validateEngramAssetsIfRequired(at: directory, name: name)
                    return
                } catch {
                    continue
                }
            }
            throw error
        }
    }

    private static func isStepJANGTQName(_ value: String) -> Bool {
        let normalized =
            value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        return normalized.contains("step-3.7")
            && normalized.contains("jangtq")
    }

    private static func isMiMoOrN2JANGTQName(_ value: String) -> Bool {
        let normalized =
            value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard normalized.contains("jangtq") else { return false }
        return ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(normalized)
    }

    /// Build the ordered list of HF `<org>/<repo>` candidates to try when
    /// auto-fetching a sidecar. Strict gating up-front so we never hit the
    /// network on garbage, and case-tolerant so a lowercased model id
    /// (osaurus's chat router lowercases names internally) still resolves
    /// to the canonical-cased HF org.
    ///
    /// Resolution order:
    ///   1. If the supplied id is a valid `<org>/<repo>`, try it FIRST
    ///      verbatim — for users with a custom-cased org that genuinely
    ///      ships the sidecar at that exact path.
    ///   2. Always append canonical-cased fallbacks built from the
    ///      basename (the part after the last `/`, or the whole id for
    ///      flat-layout): `OsaurusAI/<basename>`, `JANGQ-AI/<basename>`,
    ///      `mlx-community/<basename>`. This recovers from both
    ///      case-mismatch (`jangq-ai/...` → `JANGQ-AI/...`) and
    ///      wrong-org-guess scenarios.
    ///   3. Each candidate is independently `isValidHFRepoId`-validated;
    ///      duplicates are pruned in order so the canonical id never
    ///      gets retried via a fallback.
    ///   4. Empty / malformed input → empty list, no fetch.
    static func jangtqHFRepoCandidates(for modelId: String) -> [String] {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var ordered: [String] = []
        var seen: Set<String> = []
        func add(_ s: String) {
            guard isValidHFRepoId(s), !seen.contains(s) else { return }
            seen.insert(s)
            ordered.append(s)
        }

        // Determine the basename — only TRUSTED for two shapes:
        //   1. Valid `<org>/<repo>` (basename = repo)
        //   2. Flat (no slash anywhere; basename = full id)
        // Any other shape (multi-slash, leading slash, etc.) is untrusted
        // and produces zero candidates so we never speculatively hit the
        // network with garbage.
        let basename: String?
        if isValidHFRepoId(trimmed) {
            // Verbatim canonical id is tried FIRST.
            add(trimmed)
            basename = trimmed.split(separator: "/").last.map(String.init)
        } else if !trimmed.contains("/") {
            // Pure flat layout — id IS the basename.
            basename = trimmed
        } else {
            return []  // Malformed (multi-slash, leading/trailing slash, …).
        }

        // Canonical-cased org fallbacks. OsaurusAI is the curated
        // publisher and ships the most user-facing JANGTQ + MXFP4
        // bundles, so it goes FIRST. JANGQ-AI is the user's primary
        // JANGTQ research org. mlx-community covers community quants.
        guard let base = basename, !base.isEmpty else { return ordered }
        let knownJANGTQOrgs = ["OsaurusAI", "JANGQ-AI", "mlx-community"]
        for org in knownJANGTQOrgs {
            add("\(org)/\(base)")
        }
        return ordered
    }

    /// Streams `url` into `dest` using an atomic temp-file → rename so a
    /// crashed/cancelled download never leaves a partial sidecar in place
    /// (which the next preflight would then misread as "present, fine").
    /// Overridable via `sidecarFetcherForTests` so unit tests don't have
    /// to hit the real network.
    static func fetchSidecar(from url: URL, to dest: URL) async throws {
        if let injected = $sidecarFetcherForTests.wrappedValue {
            try await injected(url, dest)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let (tempURL, response) = try await GlobalProxySettings.sharedSession().download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(
                domain: "ModelRuntime",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) fetching sidecar"]
            )
        }

        // Sanity: a real safetensors sidecar will be far larger than a stray
        // 404 HTML page that somehow returned 200. Reject zero-byte writes.
        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let size = (attrs[.size] as? Int64) ?? 0
        guard size > 0 else {
            throw NSError(
                domain: "ModelRuntime",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Sidecar fetch returned 0 bytes"]
            )
        }

        // Cross-volume safe + race tolerant install of the temp file:
        //   - moveItem fails with EXDEV when temp + dest are on different
        //     volumes (system temp vs an external drive like /Volumes/...).
        //     Fall back to copy + delete.
        //   - If a concurrent caller raced us and already wrote the dest
        //     between our removeItem and move/copy, treat that as a win and
        //     drop our copy on the floor — the post-fetch validator will
        //     accept whichever sidecar is on disk.
        let fm = FileManager.default
        let tmpDest = dest.deletingLastPathComponent()
            .appendingPathComponent(".jangtq_runtime.\(UUID().uuidString).part")

        do {
            try fm.copyItem(at: tempURL, to: tmpDest)
        } catch {
            // copy failed (permissions, disk full, etc.) — try a direct rename
            // as a last resort; if that ALSO fails, surface the error.
            try fm.moveItem(at: tempURL, to: tmpDest)
        }

        defer { try? fm.removeItem(at: tmpDest) }

        // Atomic in-volume rename. If the dest already exists (concurrent
        // fetch won), `replaceItem` swaps without error. Use replaceItemAt
        // because it handles "dest already exists" cleanly and stays atomic.
        if fm.fileExists(atPath: dest.path) {
            // Another writer beat us. Keep theirs.
            return
        }
        do {
            _ = try fm.replaceItemAt(dest, withItemAt: tmpDest)
        } catch {
            // Last-chance race recovery: if dest now exists, accept it.
            if fm.fileExists(atPath: dest.path) {
                return
            }
            throw error
        }
    }

    /// True iff `id` looks like a real Hugging Face `<org>/<repo>` path —
    /// strict enough that we never fire the auto-fetch on garbage input.
    /// Allowed chars match HF's repo-name rules: ASCII letters, digits,
    /// `-`, `_`, `.`. Each segment must be 1..96 chars; exactly one `/`
    /// separator; no leading / trailing slash; no whitespace anywhere.
    static func isValidHFRepoId(_ id: String) -> Bool {
        guard !id.isEmpty,
            !id.hasPrefix("/"),
            !id.hasSuffix("/")
        else { return false }
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2 else { return false }
        let allowed = CharacterSet(
            charactersIn:
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
        )
        for seg in segments {
            let s = String(seg)
            guard !s.isEmpty, s.count <= 96 else { return false }
            guard s.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
            // Block `.` and `..` segments outright — they're individually
            // composed of allowed chars but represent path-traversal-style
            // paths that HF refuses anyway.
            guard s != "." && s != ".." else { return false }
        }
        return true
    }

    /// Test-only injection point. Production code never sets this.
    /// Stored as a `@TaskLocal` so parallel tests don't race on a single
    /// global, and so each test's override is naturally scoped to its own
    /// task tree via `withValue { ... }`.
    @TaskLocal
    static var sidecarFetcherForTests: (@Sendable (_ url: URL, _ dest: URL) async throws -> Void)? = nil

    /// Pure, testable sibling of `findLocalDirectory` that takes the root
    /// explicitly. Exposed at module scope so the symlink-resolution
    /// behavior (the reason `findLocalDirectory` doesn't silently disagree
    /// with `ModelManager.scanLocalModels` anymore) can be covered by a
    /// unit test without standing up an `actor` or a bookmarked picker dir.
    static func resolveLocalModelDirectory(forModelId id: String, in base: URL) -> URL? {
        let parts = id.split(separator: "/").map(String.init)
        let url = parts.reduce(base) { partial, component in
            partial.appendingPathComponent(component)
        }
        let fm = FileManager.default
        let trexInspector = LocalRuntimeBackends.trexBundleInspector

        func isGGUFFile(_ candidateURL: URL) -> URL? {
            let resolved = candidateURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
                !isDir.boolValue,
                resolved.pathExtension.lowercased() == "gguf"
            else { return nil }
            return resolved
        }

        func loadableBundle(_ candidateURL: URL) -> (url: URL, isLeafConfigBundle: Bool)? {
            if let gguf = isGGUFFile(candidateURL) {
                return (gguf, true)
            }
            let resolved = candidateURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
                isDir.boolValue
            else { return nil }

            let hasConfig = fm.fileExists(atPath: resolved.appendingPathComponent("config.json").path)
            if hasConfig {
                let directWeightSentinels = [
                    "model.safetensors",
                    "model.safetensors.index.json",
                    "weights.safetensors",
                    "model-00001-of-00001.safetensors",
                ]
                if directWeightSentinels.contains(where: {
                    fm.fileExists(atPath: resolved.appendingPathComponent($0).path)
                }) {
                    return (resolved, true)
                }
                for shardCount in 2 ... 256 {
                    let candidate = String(format: "model-00001-of-%05d.safetensors", shardCount)
                    if fm.fileExists(atPath: resolved.appendingPathComponent(candidate).path) {
                        return (resolved, true)
                    }
                }
                if trexInspector?.canLoad(directory: resolved) == true {
                    return (resolved, true)
                }
                return nil
            }
            if trexInspector?.canLoad(directory: resolved) == true {
                return (resolved, false)
            }
            return nil
        }

        // Resolve symlinks before `contentsOfDirectory`: on macOS
        // `contentsOfDirectory(at:)` returns POSIX ENOTDIR when the URL points
        // at a symbolic link to a directory (even though the target itself is
        // a directory and `fileExists` happily follows the link). Users who
        // keep models outside the default root and symlink them into the
        // picker directory would otherwise hit "Model not downloaded" on
        // every load despite `scanLocalModels` discovering the same repo —
        // that discovery path already resolves symlinks per-level, so keeping
        // the two symmetric here closes the asymmetry.
        if let direct = loadableBundle(url) {
            return direct.url
        }
        if url.pathExtension.lowercased() != "gguf",
            let directGGUF = isGGUFFile(url.appendingPathExtension("gguf"))
        {
            return directGGUF
        }

        let requested = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !requested.isEmpty else { return nil }
        let requestedBase = requested.split(separator: "/").last.map(String.init) ?? requested
        func withoutCrackSuffix(_ value: String) -> String {
            value.hasSuffix("-crack") ? String(value.dropLast("-crack".count)) : value
        }
        let requestedAliases: Set<String> = [
            requested,
            requestedBase,
            withoutCrackSuffix(requested),
            withoutCrackSuffix(requestedBase),
        ]

        func scan(_ directory: URL, prefix: [String], maxDepth: Int) -> URL? {
            guard maxDepth > 0,
                let entries = try? fm.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else { return nil }

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let resolved = entry.resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { continue }

                let components = prefix + [entry.lastPathComponent]
                if !isDir.boolValue {
                    if let gguf = isGGUFFile(entry) {
                        let full = components.joined(separator: "/").lowercased()
                        let baseName = entry.lastPathComponent.lowercased()
                        let stem = entry.deletingPathExtension().lastPathComponent.lowercased()
                        let fullStem = (prefix + [entry.deletingPathExtension().lastPathComponent])
                            .joined(separator: "/")
                            .lowercased()
                        let aliases: Set<String> = [full, baseName, stem, fullStem]
                        if !requestedAliases.isDisjoint(with: aliases) {
                            return gguf
                        }
                    }
                    continue
                }

                if let bundle = loadableBundle(entry) {
                    let full = components.joined(separator: "/").lowercased()
                    let base = entry.lastPathComponent.lowercased()
                    let aliases: Set<String> = [
                        full, base, withoutCrackSuffix(full), withoutCrackSuffix(base),
                    ]
                    if !requestedAliases.isDisjoint(with: aliases) {
                        return bundle.url
                    }
                    if bundle.isLeafConfigBundle {
                        continue
                    }
                }

                if let match = scan(resolved, prefix: components, maxDepth: maxDepth - 1) {
                    return match
                }
            }
            return nil
        }

        return scan(base, prefix: [], maxDepth: 3)
    }
}
