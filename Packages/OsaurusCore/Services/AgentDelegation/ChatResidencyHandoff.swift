//
//  ChatResidencyHandoff.swift
//  osaurus
//
//  Shared single-residency model handoff for agent-spawned subagent jobs
//  (image generation/edit and local text delegation). When a LOCAL orchestrator
//  chat model is resident, it must be unloaded so the subagent/task model can
//  take the GPU exclusively, then reloaded after the job so the original turn
//  continues. Cloud/API orchestrators never trigger this — nothing is resident
//  to unload.
//
//  This is the reusable core of the flow `NativeImageJobCoordinator` already
//  performs for image jobs; `TextSubagentKind` (the `spawn` tool) uses it for
//  the text path via the shared `ResidencyHandoff` middleware.
//

import Darwin
import Foundation
import os

/// Models unloaded by a handoff, to be reloaded when the job finishes.
///
/// `restoreModelNames` is the list the restore leg reloads. It defaults to
/// `unloadedModelNames`, and differs only for a RESTORE-ONLY lease: the
/// delegation sequence found the invoking chat model not loaded (evicted by
/// memory pressure, a prior API request, or never warmed) — nothing to
/// unload, but the sequence still ends with the chat model loaded back so
/// the chat turn continues on its own model either way.
struct ChatResidencyLease: Sendable, Equatable {
    var unloadedModelNames: [String]
    var restoreModelNames: [String]
    var unloadedParentIdentity: ModelResidencyIdentity?
    /// Detached cleanup must not turn a schedule/API/plugin parent into a
    /// legacy chat-owned preload before its next generation resumes.
    var parentSource: RequestSource?
    /// Per-agent "Keep Cache in RAM" override active on the unloaded parent so
    /// restoring the parent avoids a redundant cache reconfigure / teardown on
    /// the next chat turn.
    var parentKeepCacheInRAM: Bool?
    /// Per-agent TREX expert SSD offload override active on the unloaded parent
    /// so restoring the parent avoids a redundant weight reload on the next turn.
    var parentExpertOffload: TrexExpertOffloadOverride?
    /// The parent may itself belong to an outer delegation. Restore that owner,
    /// never the inner image job's token, after the temporary unload.
    var parentOwnershipToken: ModelResidencyOwnershipToken?
    let childOwnershipToken: ModelResidencyOwnershipToken

    init(
        unloadedModelNames: [String],
        restoreModelNames: [String]? = nil,
        unloadedParentIdentity: ModelResidencyIdentity? = nil,
        parentSource: RequestSource? = nil,
        parentKeepCacheInRAM: Bool? = nil,
        parentExpertOffload: TrexExpertOffloadOverride? = nil,
        parentOwnershipToken: ModelResidencyOwnershipToken? = nil,
        childOwnershipToken: ModelResidencyOwnershipToken = ModelResidencyOwnershipToken()
    ) {
        self.unloadedModelNames = unloadedModelNames
        self.restoreModelNames = restoreModelNames ?? unloadedModelNames
        self.unloadedParentIdentity = unloadedParentIdentity
        self.parentSource = parentSource
        self.parentKeepCacheInRAM = parentKeepCacheInRAM
        self.parentExpertOffload = parentExpertOffload
        self.parentOwnershipToken = parentOwnershipToken
        self.childOwnershipToken = childOwnershipToken
    }

    /// Detached cleanup must restore the saved ownership, not inherit the
    /// current task's owner or erase the surrounding delegation's claim.
    func withParentOwnership<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        try await ModelResidencyOwnershipContext.$childOwnershipToken.withValue(parentOwnershipToken) {
            try await body()
        }
    }

    static var empty: ChatResidencyLease {
        ChatResidencyLease(unloadedModelNames: [])
    }
    /// True when there is nothing to reload afterwards.
    var isEmpty: Bool { restoreModelNames.isEmpty }
    /// True when the chat model was NOT loaded when the sequence began and
    /// the lease only carries the restore leg.
    var isRestoreOnly: Bool { unloadedModelNames.isEmpty && !restoreModelNames.isEmpty }
}

/// Controls whether a displaced local draft LLM should be reloaded once a
/// local media job finishes. Interactive chat tools use `.restoreAlways`,
/// while workflow media steps use `.restoreOnlyIfChatNeedsIt` so standalone
/// workflow runs do not pay a redundant LLM reload unless a live `.chat`
/// hold actually needs the model back.
enum ResidencyRestorePolicy: Sendable, Equatable {
    case restoreAlways
    case restoreOnlyIfChatNeedsIt
}

enum ChatResidencyHandoff {
    private static let logger = Logger(
        subsystem: "com.dinoki.osaurus",
        category: "ChatResidencyHandoff"
    )

    /// Pure restore policy evaluator (unit-tested with no runtime).
    static func shouldRestore(
        policy: ResidencyRestorePolicy,
        hasLiveChatHold: Bool,
        isInteractiveChatCaller: Bool
    ) -> Bool {
        switch policy {
        case .restoreAlways:
            return true
        case .restoreOnlyIfChatNeedsIt:
            return hasLiveChatHold || isInteractiveChatCaller
        }
    }

    /// Live restore decision querying `ModelRuntime` for `.chat`-origin holds.
    static func shouldRestore(
        _ lease: ChatResidencyLease,
        policy: ResidencyRestorePolicy,
        isInteractiveChatCaller: Bool
    ) async -> Bool {
        guard !lease.isEmpty else { return false }
        switch policy {
        case .restoreAlways:
            return true
        case .restoreOnlyIfChatNeedsIt:
            if isInteractiveChatCaller { return true }
            for name in lease.restoreModelNames {
                if await ModelRuntime.shared.hasLiveChatHold(for: name) {
                    return true
                }
            }
            return false
        }
    }

    /// Restore the orchestrator, logging (not swallowing) a failure. Use on the
    /// cleanup / failure paths where the caller can't propagate — a reload
    /// failure leaves the chat model unloaded, which must be diagnosable rather
    /// than silently lost (was `try? await restore(...)`).
    @discardableResult
    static func restoreBestEffort(
        _ lease: ChatResidencyLease,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async -> [String] {
        do {
            return try await restore(lease, onPhase: onPhase)
        } catch {
            logger.error(
                "Orchestrator restore failed after a subagent job — chat model left unloaded: \(error.localizedDescription, privacy: .public)"
            )
            return []
        }
    }

    /// Conditional best-effort restore: releases owned child models always, and
    /// reloads displaced parent models only when `policy` says a caller needs them.
    @discardableResult
    static func restoreBestEffort(
        _ lease: ChatResidencyLease,
        policy: ResidencyRestorePolicy,
        isInteractiveChatCaller: Bool,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async -> [String] {
        let shouldReload = await shouldRestore(
            lease,
            policy: policy,
            isInteractiveChatCaller: isInteractiveChatCaller
        )
        guard shouldReload else {
            _ = try? await releaseOwnedChildModels(lease, onPhase: onPhase)
            if !lease.isEmpty {
                logger.info(
                    "Skipping draft LLM restore for \(lease.restoreModelNames.joined(separator: ", "), privacy: .public) (restorePolicy=restoreOnlyIfChatNeedsIt, no live chat hold)"
                )
            }
            return []
        }
        return await restoreBestEffort(lease, onPhase: onPhase)
    }

    enum HandoffError: Error, CustomStringConvertible, LocalizedError {
        case chatBusy
        case insufficientMemory(neededGB: Double, availableGB: Double)
        case restoreFailed(models: [String])
        case parentNotReclaimable(String)
        case restoreBlocked(parent: String, protectedResidents: [String])
        case ownedChildCleanupFailed(models: [String])
        var description: String {
            switch self {
            case .chatBusy:
                return "local chat generation did not become idle before the subagent memory handoff"
            case let .insufficientMemory(neededGB, availableGB):
                return String(
                    format:
                        "Memory check refused the task: the subagent's model needs ~%.1f GB but only ~%.1f GB would be available after freeing the chat model. Use a smaller model for the subagent or free memory.",
                    neededGB,
                    availableGB
                )
            case let .restoreFailed(models):
                return
                    "failed to reload the chat model(s) after the subagent job (the orchestrator may need to be re-selected): "
                    + models.joined(separator: ", ")
            case let .parentNotReclaimable(model):
                return
                    "the exact invoking parent model '\(model)' was no longer owned by "
                    + "the current turn's inference surface, so the handoff refused to "
                    + "unload another process resident"
            case let .restoreBlocked(parent, protectedResidents):
                return
                    "restore of invoking parent '\(parent)' was blocked because unrelated "
                    + "resident model(s) are protected: "
                    + protectedResidents.joined(separator: ", ")
            case let .ownedChildCleanupFailed(models):
                return
                    "the handoff could not safely release its owned child model(s): "
                    + models.joined(separator: ", ")
            }
        }

        /// Preserve the typed handoff reason when this error crosses the
        /// generic tool-envelope boundary. Without `LocalizedError`, Swift's
        /// NSError bridge replaces these actionable messages with an opaque
        /// `HandoffError error N`, leaving the parent model to guess why the
        /// spawn failed.
        var errorDescription: String? { description }
    }

    /// Host capacity available without swapping non-purgeable anonymous state.
    /// Includes file-backed pages on either active or inactive queues. This is
    /// an estimate of reclaimable capacity, not a model's physical footprint.
    static func availableMemoryBytes() -> Int64 {
        sampledAvailableMemoryBytes() ?? 0
    }

    /// Preserve failure separately from a successful zero-headroom sample.
    /// Legacy load callers fail closed through availableMemoryBytes().
    static func sampledAvailableMemoryBytes() -> Int64? {
        var vmInfo = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var rawPage: vm_size_t = 0
        guard host_page_size(host, &rawPage) == KERN_SUCCESS, rawPage > 0 else { return nil }
        return reclaimableMemoryBytes(
            physicalBytes: Int64(ProcessInfo.processInfo.physicalMemory),
            pageSize: Int64(rawPage),
            freePages: Int64(vmInfo.free_count),
            fileBackedPages: Int64(vmInfo.external_page_count),
            purgeablePages: Int64(vmInfo.purgeable_count),
            speculativePages: Int64(vmInfo.speculative_count)
        )
    }

    /// Count the reclaimable page classes directly. HOST_VM_INFO64's free
    /// count includes speculative pages, which are also file-backed: subtract
    /// that overlap once. Purgeable pages are unwired anonymous pages, separate
    /// from file-backed pages. Inactive anonymous pages are not free capacity.
    ///
    /// Deriving this as physical - wired - compressed - internal can report
    /// zero on hosts whose internal aggregate exceeds physical RAM. Neither
    /// queue totals nor a guessed scale factor repair that aggregate.
    /// Malformed/overflowing snapshots retain the existing zero-capacity result.
    static func reclaimableMemoryBytes(
        physicalBytes: Int64,
        pageSize: Int64,
        freePages: Int64,
        fileBackedPages: Int64,
        purgeablePages: Int64,
        speculativePages: Int64
    ) -> Int64 {
        guard physicalBytes > 0, pageSize > 0,
            freePages >= 0, fileBackedPages >= 0, purgeablePages >= 0,
            speculativePages >= 0,
            speculativePages <= freePages,
            speculativePages <= fileBackedPages
        else { return 0 }
        let (first, overflow1) = (freePages - speculativePages)
            .addingReportingOverflow(fileBackedPages)
        let (availablePages, overflow2) = first.addingReportingOverflow(purgeablePages)
        let (availableBytes, overflow3) = availablePages.multipliedReportingOverflow(by: pageSize)
        guard !overflow1, !overflow2, !overflow3, availableBytes <= physicalBytes else { return 0 }
        return availableBytes
    }

    /// Refuse-before-evict preflight. With `requiredBytes` (the spawn model's
    /// on-disk size) and the bytes that unloading the resident chat models will
    /// free, decide whether the spawn model fits BEFORE anything is unloaded —
    /// so a too-large job never leaves the user with the orchestrator evicted
    /// and nothing loaded. `requiredBytes <= 0` or `enabled == false` skips the
    /// check. Throws `.insufficientMemory` when it won't fit.
    static let headroomBytes: Int64 = 3 * 1024 * 1024 * 1024

    static func memoryPreflight(
        requiredBytes: Int64,
        enabled: Bool,
        physicalCapacityOnly: Bool = false,
        estimateIncludesWorkspace: Bool = false,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws {
        guard enabled, requiredBytes > 0 else { return }
        // Models occupy more resident RAM than their on-disk weights (KV +
        // activations + framework overhead); inflate the on-disk estimate.
        let inflation = estimateIncludesWorkspace ? 1.0 : 1.3
        let needed = Int64(Double(requiredBytes) * inflation) + headroomBytes
        // Disk shard sizes are not resident/releasable bytes. The host sample
        // already includes reclaimable file-backed pages, and a handoff may
        // release only its exact parent. Never add all chat-owned shard sizes.
        let projected = physicalCapacityOnly
            ? Int64(ProcessInfo.processInfo.physicalMemory) : availableMemoryBytes()
        if projected < needed {
            let neededGB = Double(needed) / 1_073_741_824
            let availableGB = Double(projected) / 1_073_741_824
            onPhase(
                "ram_preflight_refused",
                String(format: "need ~%.1f GB, ~%.1f GB available", neededGB, availableGB)
            )
            throw HandoffError.insufficientMemory(neededGB: neededGB, availableGB: availableGB)
        }
    }

    /// Best-effort size (bytes) of the weights an installed chat model keeps
    /// resident, used as the spawn-model `requiredBytes` for the text/spawn RAM
    /// preflight: the download minus SSD-resident tables, the same figure the
    /// model cards' memory estimate uses. Allosaurus downloads 94.6 GB but keeps
    /// ~57 GB of n-gram tables on SSD; sizing it by download refused it on a
    /// 96 GB Mac. Falls back to summing the model directory when the catalog has
    /// no size estimate (e.g. a manually-placed bundle). Returns 0 when unknown
    /// → the preflight is skipped.
    static func estimatedChatModelBytes(named name: String) -> Int64 {
        let models = ModelManager.discoverLocalModels()
        guard let model = models.first(where: { $0.name == name || $0.id == name }) else {
            return 0
        }
        return requiredResidentBytes(for: model)
    }

    static func requiredResidentBytes(for model: MLXModel) -> Int64 {
        // INVARIANT: price resident weights rather than SSD-backed tables;
        // unknown sizes retain the existing directory fallback and admission
        // policy. Guarded by ChatResidencyHandoffPreflightSizingTests.
        let engine = LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .text,
            modelId: model.id,
            modelName: model.name
        )
        if engine == .trex,
            FileManager.default.fileExists(atPath: model.localDirectory.path)
        {
            let trexBytes = ModelRuntime.engineAwareResidentWeightBytes(
                modelId: model.id,
                modelName: model.name,
                directory: model.localDirectory,
                rawWeightsBytes: model.weightSizeBytes ?? model.downloadSizeBytes ?? model.residentWeightEstimateBytes,
                engine: .trex
            )
            if trexBytes > 0 {
                return Int64(clamping: trexBytes)
            }
        }
        if let bytes = model.residentWeightEstimateBytes { return bytes }
        return directorySizeBytes(model.localDirectory)
    }

    private static func directorySizeBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard
            let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// Wait for chat generation to go idle, then unload only the exact owned
    /// invoking parent. Other resident models are never reclamation authority.
    /// Returns its restore lease (empty for a cloud/unknown parent).
    ///
    /// `restoreParentWhenNotResident` is the delegation sequence's parity leg:
    /// when the invoking parent is an INSTALLED local model that is simply not
    /// loaded right now, return a restore-only lease (nothing unloaded, parent
    /// queued for reload) instead of refusing, so the sequence ends with the
    /// chat model loaded back whether or not it was loaded at the start.
    /// Shared delegation and image jobs opt into this restore-only leg.
    /// Waits (`15...300`s clamped, cancellation-safe, pausing `queueWait`) for
    /// transiently active models / chat generation to drain, then atomically
    /// reclaims confirmed-idle unrelated models (vMLX & TREX) without scheduling
    /// them for restore.
    @discardableResult
    static func waitAndReclaimIdleResidents(
        targetModelName: String,
        waitForActiveModels: [String],
        reclaimableIdleModels: [String],
        maxElapsedSeconds: Int,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws -> [String] {
        let waitTargets = Array(Set(waitForActiveModels + reclaimableIdleModels)).sorted()
        guard !waitTargets.isEmpty else { return [] }

        let clampedSeconds = Double(max(15, min(maxElapsedSeconds, 300)))
        onPhase("waiting_for_chat_idle", "waiting for active local work to finish before reclaiming idle models")
        let waitOutcome = try await ChatExecutionContext.withQueueWaitPaused {
            try await ModelRuntime.shared.waitUntilReclaimable(
                modelNames: waitTargets,
                excludingConversationHold: ConversationResidencyHoldContext.current,
                excludingChildOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken,
                timeoutSeconds: clampedSeconds,
                clampToHandoffWindow: true,
                waitForChatCoordinator: true
            )
        }
        switch waitOutcome {
        case .reclaimable:
            break
        case .timedOut:
            throw HandoffError.chatBusy
        case .hardBlocked(let blockersByModel):
            let formatted = blockersByModel.keys.sorted().joined(separator: ", ")
            throw SubagentError.unavailable(
                "Cannot hand off to local model '\(targetModelName)' while a voice call or another handoff is using: \(formatted). Try again when that work finishes.",
                reason: .modelBusy
            )
        }

        guard !reclaimableIdleModels.isEmpty else { return [] }
        onPhase("unloading_chat_models", reclaimableIdleModels.joined(separator: ", "))
        let reclaimResult = try await ChatExecutionContext.withQueueWaitPaused {
            try await ModelRuntime.shared.reclaimIdleResidents(
                modelNames: reclaimableIdleModels,
                excludingConversationHold: ConversationResidencyHoldContext.current,
                excludingChildOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken,
                respectConversationHolds: false,
                reason: .handoff,
                leaseDrainTimeoutSeconds: clampedSeconds
            )
        }
        if !reclaimResult.blockedModels.isEmpty {
            let hardBlocked = reclaimResult.blockedModels.compactMap { name, blockers in
                blockers.contains(where: \.isHardRefusalBlocker) ? name : nil
            }.sorted()
            if !hardBlocked.isEmpty {
                throw SubagentError.unavailable(
                    "Cannot hand off to local model '\(targetModelName)' while a voice call or another handoff is using: \(hardBlocked.joined(separator: ", ")). Try again when that work finishes.",
                    reason: .modelBusy
                )
            }
            throw HandoffError.chatBusy
        }
        return reclaimResult.unloadedModels
    }

    static func unloadResidentChatModels(
        parentModelName: String? = nil,
        maxElapsedSeconds: Int,
        restoreParentWhenNotResident: Bool = false,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws -> ChatResidencyLease {
        let clampedSeconds = Double(max(15, min(maxElapsedSeconds, 300)))
        let requestedParent =
            parentModelName ?? ChatExecutionContext.currentModelName
        let trimmedParent = requestedParent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let waitTargets: [String]? = (trimmedParent?.isEmpty == false) ? [trimmedParent!] : nil

        onPhase("waiting_for_chat_idle", "waiting for local chat generation to become idle")
        let waitOutcome = try await ChatExecutionContext.withQueueWaitPaused {
            try await ModelRuntime.shared.waitUntilReclaimable(
                modelNames: waitTargets,
                excludingConversationHold: ConversationResidencyHoldContext.current,
                excludingChildOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken,
                timeoutSeconds: clampedSeconds,
                clampToHandoffWindow: true,
                waitForChatCoordinator: true
            )
        }
        switch waitOutcome {
        case .reclaimable:
            break
        case .timedOut:
            throw HandoffError.chatBusy
        case .hardBlocked(let blockersByModel):
            let formatted = blockersByModel.keys.sorted().joined(separator: ", ")
            throw SubagentError.unavailable(
                "Cannot hand off to local model '\(trimmedParent ?? "target")' while a voice call or another handoff is using: \(formatted). Try again when that work finishes.",
                reason: .modelBusy
            )
        }

        guard let requestedParent = trimmedParent, !requestedParent.isEmpty else {
            return .empty
        }
        let currentInferenceSource =
            ChatExecutionContext.currentSessionSource?.inferenceSource
        let parentIsOwned: Bool
        if let currentInferenceSource {
            parentIsOwned = await ModelRuntime.shared.isResident(
                named: requestedParent,
                ownedBy: currentInferenceSource
            )
        } else {
            // Bare/direct callers predate typed session provenance. Preserve
            // their legacy chat-owned behavior without widening it.
            parentIsOwned = await ModelRuntime.shared.isChatOwnedResident(
                named: requestedParent
            )
        }
        let parentIdentity = await ModelRuntime.shared.residencyIdentity(
            named: requestedParent
        )
        if parentIdentity == nil, restoreParentWhenNotResident {
            // Main chat model NOT loaded: skip the unload leg, keep the restore
            // leg. Only an installed local bundle can be reloaded; a cloud or
            // unknown parent has nothing to restore and gets an empty lease.
            guard let installed = ModelManager.findInstalledModel(named: requestedParent)
            else {
                return .empty
            }
            onPhase(
                "chat_model_not_loaded",
                "\(installed.name) is not loaded; it will be loaded back after the delegate runs"
            )
            return ChatResidencyLease(
                unloadedModelNames: [],
                restoreModelNames: [installed.name],
                unloadedParentIdentity: nil,
                parentSource: currentInferenceSource,
                parentOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken,
                childOwnershipToken: ModelResidencyOwnershipToken()
            )
        }
        guard let identity = parentIdentity, parentIsOwned else {
            throw HandoffError.parentNotReclaimable(requestedParent)
        }

        let parentKeepCacheInRAM = await ModelRuntime.shared.keepCacheInRAMOverride(
            named: identity.modelName
        )
        let parentExpertOffload = await ModelRuntime.shared.expertOffloadOverride(
            named: identity.modelName
        )
        let token = ModelResidencyOwnershipToken()
        onPhase("unloading_chat_models", identity.modelName)
        let result = await ChatExecutionContext.withQueueWaitPaused {
            await ModelRuntime.shared.unloadExact(
                identity,
                leaseDrainTimeoutSeconds: clampedSeconds
            )
        }
        guard result.result == .unloaded else {
            throw HandoffError.parentNotReclaimable(requestedParent)
        }
        return ChatResidencyLease(
            unloadedModelNames: [identity.modelName],
            unloadedParentIdentity: identity,
            parentSource: currentInferenceSource,
            parentKeepCacheInRAM: parentKeepCacheInRAM,
            parentExpertOffload: parentExpertOffload,
            parentOwnershipToken: result.ownershipToken,
            childOwnershipToken: token
        )
    }

    /// Reload the models that `unloadResidentChatModels` unloaded (or queued
    /// for reload in a restore-only lease). Safe to call with `.empty`
    /// (no-op). Best-effort: callers should also call this on the failure
    /// path so the orchestrator is never left unloaded.
    ///
    /// Two ordered legs of the delegation RAM-safety sequence: first
    /// `releaseOwnedChildModels` (unload the delegate model this handoff
    /// cold-loaded), then `reloadParent` (load the chat model back). Kept as
    /// one call for the image coordinator and other single-step callers; the
    /// spawn handoff drives the two legs separately so the order is visible.
    @discardableResult
    static func restore(
        _ lease: ChatResidencyLease,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws -> [String] {
        _ = try await releaseOwnedChildModels(lease, onPhase: onPhase)
        return try await reloadParent(lease, onPhase: onPhase)
    }

    /// Sequence leg "unload the delegate model": release every model whose
    /// residency this handoff cold-loaded (tracked by the lease's ownership
    /// token). Pre-existing residents are never touched. Returns the names
    /// released.
    @discardableResult
    static func releaseOwnedChildModels(
        _ lease: ChatResidencyLease,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws -> [String] {
        try await ChatExecutionContext.withQueueWaitPaused {
            let ownedChildren = await ModelRuntime.shared.childOwnedResidentNames(
                by: lease.childOwnershipToken
            )
            guard !ownedChildren.isEmpty else { return [] }
            onPhase("releasing_delegate_model", ownedChildren.joined(separator: ", "))
            var cleanupFailures: [String] = []
            var released: [String] = []
            for child in ownedChildren {
                let result = await ModelRuntime.shared.unloadChildOwned(
                    name: child,
                    by: lease.childOwnershipToken,
                    leaseDrainTimeoutSeconds: 5
                )
                if result != .unloaded && result != .notResident {
                    cleanupFailures.append(child)
                } else {
                    released.append(child)
                }
            }
            guard cleanupFailures.isEmpty else {
                throw HandoffError.ownedChildCleanupFailed(models: cleanupFailures)
            }
            return released
        }
    }

    /// Sequence leg "load the main chat model back": reload every name in the
    /// lease's restore list through the normal warm load path (prefix cache
    /// intact; `.handoffRestore` intent). Verified resident after the load.
    @discardableResult
    static func reloadParent(
        _ lease: ChatResidencyLease,
        onPhase: (_ phase: String, _ detail: String) -> Void = { _, _ in }
    ) async throws -> [String] {
        guard !lease.isEmpty else { return [] }
        return try await ChatExecutionContext.withQueueWaitPaused {
            onPhase("restoring_chat_models", lease.restoreModelNames.joined(separator: ", "))

            // Surface the reload in the chat input's "Loading Model…" indicator.
            // `preload` bypasses `generateEventStream` (which is what normally bumps
            // this counter), so without this the post-job restore looks like a
            // frozen, empty chat while the orchestrator weights reload. Balanced by
            // the `defer` across every exit (success, retry, throw).
            InferenceProgressManager.shared.modelLoadWillStartAsync()
            defer { InferenceProgressManager.shared.modelLoadDidFinishAsync() }

            var restored: [String] = []
            var failures: [String] = []
            for name in lease.restoreModelNames {
                do {
                    try await reloadAndVerify(name, lease: lease)
                    restored.append(name)
                    continue
                } catch let error as ModelRuntime.HandoffRestoreBlockedError {
                    throw HandoffError.restoreBlocked(
                        parent: name,
                        protectedResidents: [error.protectedResident]
                    )
                } catch {
                    logger.error(
                        "Orchestrator restore: preload threw for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
                // One retry before giving up: a transient reload failure (the GPU
                // still settling behind the just-released image/teardown lane, or a
                // racing evict) must not strand the orchestrator unloaded with no
                // resident model and only a log to show for it.
                onPhase("restoring_chat_models_retry", name)
                do {
                    try await reloadAndVerify(name, lease: lease)
                    restored.append(name)
                } catch let error as ModelRuntime.HandoffRestoreBlockedError {
                    throw HandoffError.restoreBlocked(
                        parent: name,
                        protectedResidents: [error.protectedResident]
                    )
                } catch {
                    failures.append(name)
                }
            }

            guard failures.isEmpty else {
                onPhase("restore_failed", failures.joined(separator: ", "))
                throw HandoffError.restoreFailed(models: failures)
            }
            return restored
        }
    }

    /// Preload `name` and confirm it is actually resident afterwards. A bare
    /// `preload` that throws — or silently loads nothing — would otherwise be
    /// reported as a successful restore while the chat window has no model
    /// loaded. Returns `true` only when the model is in the live runtime cache
    /// after the load. Never throws: callers branch on the Bool and retry.
    private static func reloadAndVerify(
        _ name: String,
        lease: ChatResidencyLease
    ) async throws {
        try await lease.withParentOwnership {
            // This decision must be made atomically inside ModelRuntime.
            // `hasLoadInFlight() + preload()` is explicitly diagnostics-only:
            // the observation is stale after the actor hop. The restore intent
            // waits for an already-started cold load instead of cancelling it,
            // then regains the orchestrator in actor order.
            try await ModelRuntime.shared.preload(
                name: name,
                intent: .handoffRestore,
                restoreOwnershipToken: lease.childOwnershipToken,
                restoreSource: lease.parentSource,
                keepCacheInRAM: lease.parentKeepCacheInRAM,
                expertOffload: lease.parentExpertOffload
            )
        }
        let resident = await ModelRuntime.shared.cachedModelSummaries().map(\.name)
        guard resident.contains(where: {
            $0.caseInsensitiveCompare(name) == .orderedSame
        }) else {
            throw HandoffError.restoreFailed(models: [name])
        }
    }
}
