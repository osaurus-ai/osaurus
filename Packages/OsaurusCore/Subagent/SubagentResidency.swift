//
//  SubagentResidency.swift
//  OsaurusCore — Subagent framework
//
//  The shared model-residency layer for the chat-driven subagent kinds
//  (spawn, computer_use). When a kind resolves a model that is
//  a DIFFERENT local bundle than the resident orchestrator, single-GPU
//  residency requires unloading the chat model for the run and reloading it
//  after — exactly the flow `spawn` (`TextSubagentKind`) pioneered. This
//  generalizes that decision so every kind reads it once instead of
//  re-deriving the live-residency check + reject-before-evict gate inline.
//
//  The decision is split into a pure `decidePlan` (no `ModelRuntime` /
//  `ModelManager`, so it unit-tests with no GPU) and a live `resolve` wrapper
//  the kinds call. `handoff(for:)` maps a resolved plan onto the host's
//  `SubagentHandoff` middleware (a real `ResidencyHandoff` when it unloads,
//  otherwise the passthrough default).
//

import Foundation

/// The residency outcome a kind resolves up front (reject-before-evict): the
/// `isLocal` flag for its `ResolvedModel` plus the `ResidencyPlan` the
/// `makeHandoff()` middleware runs (or `.none` for no swap).
struct SubagentResidencyDecision: Sendable {
    /// True when the resolved model is an installed local bundle (so the host's
    /// handoff middleware may need single-GPU-residency eviction).
    let isLocal: Bool
    /// The per-run residency plan. `.none` means run in place (remote model,
    /// same as the resident orchestrator, or nothing else resident).
    let plan: ResidencyPlan
}

enum SubagentResidency {
    /// Pure residency decision — the delegation RAM-safety decision table, no
    /// `ModelRuntime` / `ModelManager`, so it unit-tests with no GPU:
    ///
    ///   remote delegate                          ⇒ run in place (no swap)
    ///   same model as the invoking parent        ⇒ run in place (no churn)
    ///   different local + handoff toggle ON      ⇒ unload main → load delegate
    ///                                              → run → unload delegate →
    ///                                              reload main (also when the
    ///                                              main model is NOT loaded:
    ///                                              the reload leg still runs)
    ///   different local + handoff toggle OFF     ⇒ retain the invoking parent
    ///                                              for the job, load the child
    ///                                              alongside it, clean up only
    ///                                              the job's owned child.
    /// Memory admission is separate: refusal must never fall back to eviction.
    ///
    /// `residentChatModels` is the live set of resident chat-model names that
    /// belong to the invoking parent (empty when the model isn't local or the
    /// parent is not loaded). `invokingParentModelName` is the parent's
    /// canonical INSTALLED local name (nil for a cloud/unknown parent) so the
    /// not-loaded state can still schedule the reload leg. `deniedMessage` is
    /// retained for call-site compatibility; the toggle no longer refuses.
    static func decidePlan(
        isLocal: Bool,
        modelName: String,
        residentChatModels: [String],
        protectedResidentModels: [String] = [],
        idleResidentModels: [String] = [],
        transientActiveModels: [String] = [],
        evictionPolicy: ModelEvictionPolicy = .strictSingleModel,
        handoffEnabled: Bool,
        ramSafetyEnabled: Bool,
        requiredBytes: Int64,
        idleWaitSeconds: Int,
        deniedMessage: String,
        invokingParentModelName: String? = nil
    ) throws -> ResidencyPlan {
        // A remote/router model never touches local GPU residency.
        guard isLocal else { return .none }

        func hardBlockerError(_ blockers: [String]) -> SubagentError {
            let formatted = Array(Set(blockers)).sorted().joined(separator: ", ")
            return SubagentError.unavailable(
                "Cannot hand off to local model '\(modelName)' while a voice call or another handoff is using: \(formatted). Try again when that work finishes.",
                reason: .modelBusy
            )
        }

        // Only a DIFFERENT resident chat model forces a swap; the same model
        // already resident as the invoking parent is reused in place. Preserve
        // the owning RAM-safety policy and target footprint so same-model
        // batched children still obey the batch admission memory clamp.
        let targetIsInvokingParentResident = residentChatModels.contains {
            $0.caseInsensitiveCompare(modelName) == .orderedSame
        }
        if targetIsInvokingParentResident {
            return ResidencyPlan(
                shouldUnload: false,
                requiredBytes: requiredBytes,
                ramSafetyEnabled: ramSafetyEnabled,
                maxElapsedSeconds: idleWaitSeconds
            )
        }

        let otherParentModels = residentChatModels.filter {
            $0.caseInsensitiveCompare(modelName) != .orderedSame
        }
        let hasLocalParentToRestore = invokingParentModelName.map {
            $0.caseInsensitiveCompare(modelName) != .orderedSame
        } == true

        let targetIsIdleResident = idleResidentModels.contains {
            $0.caseInsensitiveCompare(modelName) == .orderedSame
        }
        let otherIdleModels = idleResidentModels.filter {
            $0.caseInsensitiveCompare(modelName) != .orderedSame
        }
        let otherTransientModels = transientActiveModels.filter {
            $0.caseInsensitiveCompare(modelName) != .orderedSame
        }
        let targetIsTransientActive = transientActiveModels.contains {
            $0.caseInsensitiveCompare(modelName) == .orderedSame
        }
        let unrelatedHardBlocked = protectedResidentModels.filter {
            $0.caseInsensitiveCompare(modelName) != .orderedSame
        }
        let targetIsHardBlocked = protectedResidentModels.contains {
            $0.caseInsensitiveCompare(modelName) == .orderedSame
        }

        // Failure D: target is ALREADY loaded & idle (vMLX or TREX).
        if targetIsIdleResident {
            if !otherParentModels.isEmpty {
                // Both parent and target are already loaded and target is idle:
                // run on warm target in coexistence (zero unload/reload churn
                // and preserves parent across the run without risking restore).
                return ResidencyPlan(
                    shouldUnload: false,
                    requiredBytes: requiredBytes,
                    ramSafetyEnabled: ramSafetyEnabled,
                    maxElapsedSeconds: idleWaitSeconds,
                    coexists: true,
                    reclaimableIdleModels: [],
                    waitForActiveModels: otherTransientModels.sorted()
                )
            }
            // No local parent to protect: reuse idle target in place. Under
            // Strict, reclaim any stray unrelated idle models first.
            let reclaimUnderStrict =
                evictionPolicy == .strictSingleModel
                ? Array(Set(otherIdleModels + otherTransientModels)).sorted()
                : []
            let waitModels =
                evictionPolicy == .strictSingleModel ? otherTransientModels.sorted() : []
            if evictionPolicy == .strictSingleModel, !unrelatedHardBlocked.isEmpty {
                throw hardBlockerError(unrelatedHardBlocked)
            }
            return ResidencyPlan(
                shouldUnload: false,
                requiredBytes: requiredBytes,
                ramSafetyEnabled: ramSafetyEnabled,
                maxElapsedSeconds: idleWaitSeconds,
                coexists: false,
                reclaimableIdleModels: reclaimUnderStrict,
                waitForActiveModels: waitModels
            )
        }

        // Swap OFF (keep-parent / coexistence mode).
        if !handoffEnabled {
            if !otherParentModels.isEmpty || hasLocalParentToRestore {
                // Keep invoking parent loaded and run child alongside it via
                // CoexistenceHandoff. Wait for any transiently active work to
                // finish before launching.
                let waitModels = Array(
                    Set(otherTransientModels + (targetIsTransientActive ? [modelName] : []))
                ).sorted()
                return ResidencyPlan(
                    shouldUnload: false,
                    requiredBytes: requiredBytes,
                    ramSafetyEnabled: ramSafetyEnabled,
                    maxElapsedSeconds: idleWaitSeconds,
                    coexists: true,
                    reclaimableIdleModels: [],
                    waitForActiveModels: waitModels
                )
            }
            // Failure C: Swap OFF + no local parent + other resident model(s).
            if !protectedResidentModels.isEmpty {
                throw hardBlockerError(protectedResidentModels)
            }
            let nonTargetActiveOrIdle = Array(Set(otherIdleModels + otherTransientModels)).sorted()
            if !nonTargetActiveOrIdle.isEmpty {
                if evictionPolicy == .manualMultiModel {
                    // Flexible + Swap OFF + no local parent: coexist alongside
                    // idle local model(s) when RAM safety fits.
                    return ResidencyPlan(
                        shouldUnload: false,
                        requiredBytes: requiredBytes,
                        ramSafetyEnabled: ramSafetyEnabled,
                        maxElapsedSeconds: idleWaitSeconds,
                        coexists: true,
                        reclaimableIdleModels: [],
                        waitForActiveModels: otherTransientModels.sorted()
                    )
                }
                // Strict + Swap OFF + no local parent: atomically reclaim idle
                // local model(s) (waiting for transiently active ones first) so
                // the single-model slot opens cleanly without restoring them.
                return ResidencyPlan(
                    shouldUnload: false,
                    requiredBytes: requiredBytes,
                    ramSafetyEnabled: ramSafetyEnabled,
                    maxElapsedSeconds: idleWaitSeconds,
                    coexists: false,
                    reclaimableIdleModels: nonTargetActiveOrIdle,
                    waitForActiveModels: otherTransientModels.sorted()
                )
            }
            return ResidencyPlan(
                shouldUnload: false,
                requiredBytes: requiredBytes,
                ramSafetyEnabled: ramSafetyEnabled,
                maxElapsedSeconds: idleWaitSeconds,
                coexists: false,
                reclaimableIdleModels: [],
                waitForActiveModels: targetIsTransientActive ? [modelName] : []
            )
        }

        // Swap ON: immediately refuse ONLY hard-blocked models (voice call,
        // another handoff's promised keep, or another handoff's active child).
        if targetIsHardBlocked || !unrelatedHardBlocked.isEmpty {
            throw hardBlockerError(protectedResidentModels)
        }

        let reclaimableOthers = Array(Set(otherIdleModels + otherTransientModels)).sorted()
        let waitOthers = Array(
            Set(otherTransientModels + (targetIsTransientActive ? [modelName] : []))
        ).sorted()

        guard !otherParentModels.isEmpty else {
            // Parity leg: invoking parent is a known installed local model that
            // is currently unloaded. Still schedule swap so the parent reloads
            // after the delegate runs, and reclaim any unrelated idle models.
            if hasLocalParentToRestore {
                return ResidencyPlan(
                    shouldUnload: true,
                    requiredBytes: requiredBytes,
                    ramSafetyEnabled: ramSafetyEnabled,
                    maxElapsedSeconds: idleWaitSeconds,
                    coexists: false,
                    reclaimableIdleModels: reclaimableOthers,
                    waitForActiveModels: waitOthers
                )
            }
            // Failure A: cloud draft / no local parent + idle local model(s) loaded.
            // Reclaim idle models atomically (after waiting for any transiently
            // active ones) WITHOUT restoring them since there is no local parent.
            return ResidencyPlan(
                shouldUnload: false,
                requiredBytes: requiredBytes,
                ramSafetyEnabled: ramSafetyEnabled,
                maxElapsedSeconds: idleWaitSeconds,
                coexists: false,
                reclaimableIdleModels: reclaimableOthers,
                waitForActiveModels: waitOthers
            )
        }

        // Failure B & standard local→local swap: invoking local parent is loaded
        // (and possibly additional idle/transiently-active models under Flexible).
        // Swap out the parent (to restore after), and atomically reclaim any
        // unrelated idle models (without restoring them).
        return ResidencyPlan(
            shouldUnload: true,
            requiredBytes: requiredBytes,
            ramSafetyEnabled: ramSafetyEnabled,
            maxElapsedSeconds: idleWaitSeconds,
            coexists: false,
            reclaimableIdleModels: reclaimableOthers,
            waitForActiveModels: waitOthers
        )
    }

    /// Live residency decision for a resolved model name. Reads the installed
    /// bundle (`ModelManager`) + live activity snapshot (`ModelRuntime`) and
    /// feeds them to `decidePlan`. A different local model with the handoff
    /// toggle OFF uses scoped parent retention, not the ordinary interactive
    /// eviction path. Memory admission and ownership guards remain separate.
    static func resolve(
        modelName: String,
        config: SubagentConfiguration,
        idleWaitSeconds: Int,
        deniedMessage: String,
        invokingParentModelName: String?
    ) async throws -> SubagentResidencyDecision {
        let installed = ModelManager.findInstalledModel(named: modelName)
        guard let installed else { return SubagentResidencyDecision(isLocal: false, plan: .none) }
        let plan = try await planForLocalTarget(
            modelName: installed.name,
            requiredBytes: ChatResidencyHandoff.estimatedChatModelBytes(named: installed.name),
            config: config,
            idleWaitSeconds: idleWaitSeconds,
            deniedMessage: deniedMessage,
            invokingParentModelName: invokingParentModelName
        )
        return SubagentResidencyDecision(isLocal: true, plan: plan)
    }

    /// Local image bundles use a different registry, but must make the same
    /// active-vs-idle decision before any unload occurs.
    /// Callers must resolve and validate their installed target first.
    static func planForLocalTarget(
        modelName: String,
        requiredBytes: Int64,
        config: SubagentConfiguration,
        idleWaitSeconds: Int,
        deniedMessage: String,
        invokingParentModelName: String?,
        memoryEstimateIsAdvisory: Bool = false
    ) async throws -> ResidencyPlan {
        // Inspect live vMLX + TREX residency and active blockers atomically.
        let activity = await ModelRuntime.shared.residencyActivitySnapshot(
            excludingConversationHold: ConversationResidencyHoldContext.current,
            excludingChildOwnershipToken: ModelResidencyOwnershipContext.childOwnershipToken
        )
        let evictionPolicy = await MainActor.run {
            ServerConfigurationStore.load()?.modelEvictionPolicy ?? .strictSingleModel
        }

        let canonicalParentName = invokingParentModelName.flatMap {
            ModelManager.findInstalledModel(named: $0)?.name ?? $0
        }
        // The parity leg may only reload an INSTALLED local parent; a cloud
        // or unknown parent has nothing to restore.
        let installedParentName = invokingParentModelName.flatMap {
            ModelManager.findInstalledModel(named: $0)?.name
        }
        let parentIsOwned: Bool
        if let invokingParentModelName,
            let inferenceSource = ChatExecutionContext.currentSessionSource?.inferenceSource
        {
            parentIsOwned = await ModelRuntime.shared.isResident(
                named: invokingParentModelName,
                ownedBy: inferenceSource
            )
        } else if let invokingParentModelName {
            parentIsOwned = await ModelRuntime.shared.isChatOwnedResident(
                named: invokingParentModelName
            )
        } else {
            parentIsOwned = false
        }

        var invokingParentModels: [String] = []
        var hardBlockedModels: [String] = []
        var idleResidentModels: [String] = []
        var transientActiveModels: [String] = []

        for entry in activity.residents {
            let canonicalName = ModelManager.findInstalledModel(named: entry.modelName)?.name ?? entry.modelName
            let matchesParent =
                parentIsOwned
                && canonicalParentName.map { canonicalName.caseInsensitiveCompare($0) == .orderedSame } == true
            if matchesParent {
                // If the invoking parent is actively on a voice call or held by
                // another handoff's retention/deletion lease, only same-model
                // reuse is safe; swapping it out must refuse immediately.
                if entry.hasHardRefusalBlocker && canonicalName.caseInsensitiveCompare(modelName) != .orderedSame {
                    hardBlockedModels.append(canonicalName)
                } else {
                    invokingParentModels.append(canonicalName)
                }
                continue
            }

            if entry.hasHardRefusalBlocker {
                hardBlockedModels.append(canonicalName)
            } else if entry.hasTransientActiveBlocker {
                transientActiveModels.append(canonicalName)
            } else {
                // Confirmed idle (vMLX OR TREX, even under Flexible or `.never`
                // idle-unload policy).
                idleResidentModels.append(canonicalName)
            }
        }

        // Also wait on any models currently mid-load (not yet resident) across
        // vMLX and TREX so a handoff never races an in-flight cold load.
        let accountedLower = Set(
            (invokingParentModels + hardBlockedModels + idleResidentModels + transientActiveModels)
                .map { $0.lowercased() }
        )
        for loadingName in activity.loadingOnlyModels {
            let canonicalLoading = ModelManager.findInstalledModel(named: loadingName)?.name ?? loadingName
            if !accountedLower.contains(canonicalLoading.lowercased()) {
                transientActiveModels.append(canonicalLoading)
            }
        }

        return try decidePlan(
            isLocal: true,
            modelName: modelName,
            residentChatModels: invokingParentModels,
            protectedResidentModels: hardBlockedModels,
            idleResidentModels: idleResidentModels,
            transientActiveModels: transientActiveModels,
            evictionPolicy: evictionPolicy,
            handoffEnabled: config.localOrchestratorTextHandoffActive,
            ramSafetyEnabled: config.ramSafetyPreflightEnabled && !memoryEstimateIsAdvisory,
            requiredBytes: requiredBytes,
            idleWaitSeconds: idleWaitSeconds,
            deniedMessage: deniedMessage,
            invokingParentModelName: installedParentName
        )
    }

    /// Refresh only residency after scheduling/approval waits. Keep the model
    /// already selected and approved; a removed local bundle must not silently
    /// become a remote route or fall back to a newly configured model.
    static func refreshedPlan(
        for resolved: ResolvedModel,
        invokingParentModelName: String?,
        idleWaitSeconds: Int,
        deniedMessage: String
    ) async throws -> ResidencyPlan {
        guard resolved.isLocal else { return .none }
        guard let installed = ModelManager.findInstalledModel(named: resolved.id ?? resolved.name) else {
            throw SubagentError.unavailable(
                "Local model '\(resolved.name)' is no longer installed."
            )
        }
        let decision = try await resolve(
            modelName: installed.id,
            config: SubagentConfigurationStore.snapshot(),
            idleWaitSeconds: idleWaitSeconds,
            deniedMessage: deniedMessage,
            invokingParentModelName: invokingParentModelName
        )
        guard decision.isLocal else {
            throw SubagentError.unavailable(
                "Local model '\(resolved.name)' became unavailable while the run was waiting."
            )
        }
        return decision.plan
    }

    /// Map a resolved plan onto the host handoff middleware: a real
    /// `ResidencyHandoff` when it unloads or reclaims idle models, the
    /// idle-drain `CoexistenceHandoff` when both models stay resident,
    /// otherwise the passthrough default.
    static func handoff(for plan: ResidencyPlan) -> SubagentHandoff {
        if plan.shouldUnload || plan.needsIdleReclaim { return ResidencyHandoff.production { _ in plan } }
        if plan.coexists {
            return CoexistenceHandoff.production(plan: plan)
        }
        return PassthroughHandoff()
    }

    /// Map a resolved plan onto the process-wide admission class
    /// (`SubagentAdmission`): a plan that unloads resident models or reclaims
    /// idle models owns the GPU exclusively; a coexistence run ALSO admits
    /// exclusively (two resident graphs must never both generate — the run may
    /// share residency but not the GPU's producer slot); a local run without a
    /// swap shares with other in-place runs; remote never contends.
    static func admissionClass(isLocal: Bool, plan: ResidencyPlan) -> SubagentAdmissionClass {
        if plan.shouldUnload || plan.coexists || plan.needsIdleReclaim { return .localExclusive }
        return isLocal ? .localInPlace : .remote
    }
}
