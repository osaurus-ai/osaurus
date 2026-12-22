//
//  TextSubagentKind.swift
//  OsaurusCore — Subagent framework
//
//  The delegation kind behind a `run_workflow` agent step:
//
//   • `.agent(id:)`: resolve a user-configured spawnable Agent and run a real
//     chat session of that agent (its prompt + model + tools) through
//     `AgentDelegationDispatcher`.
//   • `.workspaceAgent(ref)`: run a teammate's shared agent on THEIR Mac over
//     the relay (Mode 2).
//
//  Both run through the shared host (`SubagentSession`), so the recursion
//  guard, live feed, and the optional residency handoff are shared, and hand
//  back only a compact digest. The in-memory `AgentSubagentRunner` path
//  survives ONLY for the deterministic eval seam (`modelOverride`).
//
//  `modelSource = .agent`: when the resolved run model is local and a
//  DIFFERENT chat model is resident, `makeHandoff()` vends a `ResidencyHandoff`
//  that unloads the orchestrator (single GPU residency) and reloads it after the
//  run. This holds in every direction — local→local evicts, local→remote and
//  remote→anything do not — because the shared `SubagentModelResolution.resolve`
//  runs the live residency decision for both targets. The reject-before-evict
//  policy gates (not spawnable, permission denied, handoff disabled) are resolved
//  up front so nothing is evicted before we know the run can proceed.
//

import Foundation

final class TextSubagentKind:
    SubagentKind, SubagentPostAdmissionResidencyPlanning, SubagentContextAdmission, @unchecked Sendable
{
    let capability = SubagentCapabilityRegistry.spawn

    /// What this spawn delegates to: exactly one required target per call.
    enum Target: Sendable {
        /// A delegation target agent by stable UUID (its prompt + model).
        case agent(id: UUID)
        /// A teammate's shared workspace agent, run on THEIR
        /// Mac over the relay (Mode 2). No local model resolves and no
        /// residency changes; the run is a headless dispatched chat session
        /// (`AgentDelegationDispatcher.run(target:)`), and liveness is probed
        /// when the run starts — a miss is a tool result, never a prompt change.
        case workspaceAgent(WorkspaceAgentRef)
    }

    private let target: Target
    private let input: String
    /// `continue`: reattach to this persisted worker session
    /// (returned as `session_id` by an earlier call) instead of starting a
    /// fresh one, so the worker keeps its context for a follow-up.
    let continueSessionId: UUID?
    /// Optional explicit workspace mode (an agent node's `workspaceMode`). Frozen onto the
    /// child session before turn 1 for KV-cache stability.
    private let workspaceMode: DelegationWorkspaceMode?
    /// The persisted worker session a fresh delegated run will be created
    /// under (a `continue` reuses `continueSessionId` instead).
    private let freshSessionId = UUID()
    /// Eval seam (nil in production): force the run model and keep residency
    /// passthrough, so a live spawn lane is a real cross-model column in the
    /// local-vs-frontier matrix without depending on GPU residency. The agent
    /// still resolves (only its effective model is overridden) and must be
    /// spawnable — the allow-list gate runs first.
    private let modelOverride: String?
    /// Set by a caller that already owns one interactive permission gate for
    /// this run (scripted eval lanes). Children still re-read and enforce a
    /// newly changed `.deny` policy during resolution.
    private let permissionPreauthorized: Bool

    /// A workflow agent step running this kind (`AgentNodeExecutor`). The
    /// step has already settled Allowed subagents and the `spawn`
    /// permission, chosen the folder a folder-less target inherits, and
    /// copies the target's shared files into the run itself.
    struct WorkflowStep: Sendable, Equatable {
        /// Nil for a run someone else started: their task text must not
        /// get the owner's folder.
        var launcherWorkingFolder: DelegatedWorkingFolder?
        /// The step's own timeout; the launcher's time budget is capped by it.
        var maxElapsedSeconds: Int
    }

    private let workflowStep: WorkflowStep?

    /// The dispatched session's terminal outcome, kept uncapped for a
    /// workflow step: later steps read the agent's whole reply, not the
    /// digest a model reader gets.
    private(set) var delegationOutcome: AgentDelegationOutcome?

    /// Mutable spawn authority captured around the direct Ask boundary.
    ///
    /// The permission field itself is normalized out because choosing
    /// "Always Allow" legitimately persists that one field while the panel is
    /// open. Spawn-relevant launcher, target, and shared residency values stay
    /// in the semantic fingerprint. Scoped configuration revisions catch a
    /// relevant ABA save/restore without treating an unrelated Image or
    /// Video editor save as a Spawn authority change.
    private struct AuthoritySnapshot: Sendable, Equatable {
        let configurationRevision: SpawnConfigurationAuthorityRevision
        let launcher: SpawnLauncherAuthority
        let target: SpawnTargetAuthority?
        let launcherAgentRevisions: SpawnAgentAuthorityRevisions
        let targetAgentRevision: UInt64?
        let isDefaultLauncher: Bool
        let effectivePermission: SubagentPermissionPolicy
    }

    private var approvalAuthority: AuthoritySnapshot?
    private var executionAuthority: AuthoritySnapshot?

    /// Cap on the digest handed back to the parent.
    private static let digestMaxChars = 8_000

    /// Effective iteration budget for one child run. A tool-carrying child
    /// needs at least 2 turns — the first tool call consumes a turn, so a
    /// 1-turn budget makes every tool use die at the iteration cap without a
    /// digest. Flooring here keeps a user-tuned 1-turn budget meaningful for
    /// text-only spawns while never turning a toolset into a wasted run.
    static func effectiveMaxTurns(configured: Int, hasToolset: Bool) -> Int {
        hasToolset ? max(configured, 2) : configured
    }

    /// Recorder for a clean agent run's (input, digest) turn under the target
    /// agent's memory. Injectable seam for tests; production default routes
    /// through `MemoryCoordinator.recordTurn` with `.delegated` distillation
    /// (`MemoryService.bufferDelegatedTurn`), which buffers a pending signal
    /// + debounce for the spawn's own conversation id WITHOUT re-pointing
    /// the target agent's `activeConversation` (a spawn landing
    /// mid-direct-chat must not force-distill the live session early).
    /// No transcript rows, and never sent to an external provider.
    typealias MemoryTurnRecorder = @Sendable (
        _ userMessage: String,
        _ assistantMessage: String,
        _ agentId: String,
        _ conversationId: String
    ) async -> Void

    var memoryRecorder: MemoryTurnRecorder = {
        userMessage, assistantMessage, agentId, conversationId in
        try? await MemoryCoordinator.shared.recordTurn(
            MemoryTurnRecord(
                agentId: agentId,
                conversationId: conversationId,
                transcriptConversationId: nil,
                userMessage: userMessage,
                assistantMessage: assistantMessage,
                userChunkIndex: 0,
                writesAgentTranscript: false,
                distill: .delegated
            )
        )
    }

    /// Record a CLEAN run's (input, digest) pair under the target agent's
    /// memory. Extracted static so the eligibility contract is unit-testable
    /// without a live model run: exactly one recorded turn per clean agent
    /// run; nothing when there is no target agent (`resolvedAgentId == nil`)
    /// or the target's memory is disabled. Failed/cancelled exits never
    /// reach this — `run()` throws out of the result switch first.
    static func recordCleanRun(
        targetMemoryEnabled: Bool,
        resolvedAgentId: UUID?,
        input: String,
        digest: String,
        sessionId: String,
        recorder: MemoryTurnRecorder
    ) async {
        guard targetMemoryEnabled, let targetAgentId = resolvedAgentId else { return }
        await recorder(input, digest, targetAgentId.uuidString, sessionId)
    }

    // Resolved up front in `resolveModel`, read by permission/handoff/run.
    /// The model the run resolved to, for a workflow step's failure record.
    private(set) var resolvedModelName: String?
    private var resolvedAgentName: String = ""
    private var resolvedAgentId: UUID?
    /// Workspace display name for a `.workspaceAgent` target, when the roster
    /// knows it (approval card + result payload). Set by
    /// `resolveWorkspaceAgentTarget`.
    private var resolvedWorkspaceName: String?
    /// Owner display name of a workspace target, for the approval card.
    private var resolvedOwnerName: String?
    /// Delegated targets only: the enforced run contract, derived ONCE during
    /// `resolveAgentTarget` from the launcher's budgets, the seed, the target
    /// agent's tool posture, and the context window the dispatched session
    /// would resolve. `runDelegated` enforces it; `admissionRequestEstimate`
    /// prices it. Internal (not private) so regression tests can inject a
    /// contract and assert the estimator prices exactly its ceiling.
    var delegatedContract: DelegatedRunContract?
    /// Keep enough room for the actual composed seed and one full tool round.
    /// Further rounds may compact history, as they do at the model window.
    var minimumAdmissionContextPositions: Int?
    private(set) var admissionContextWasMemoryFitted = false

    func tightenAdmissionContextPositions(to limit: Int) -> Bool {
        guard let contract = delegatedContract,
            let minimum = minimumAdmissionContextPositions,
            limit >= minimum, limit < contract.contextPositions
        else { return false }
        delegatedContract = DelegatedRunContract(
            responseTokens: contract.responseTokens,
            assistantTurns: contract.assistantTurns,
            contextPositions: limit
        )
        admissionContextWasMemoryFitted = true
        return true
    }
    private var systemPrompt: String = ""
    private var budgets = SubagentBudgets()

    /// Bounded RAM-admission pricing facts — ONLY for ceilings the child's
    /// execution path actually enforces.
    ///
    /// A DELEGATED agent target runs a real chat session of the target
    /// agent, whose enforced ceilings are the `DelegatedRunContract` derived
    /// at `resolveAgentTarget` time: `runDelegated` hands the contract to
    /// the dispatched session (`ChatSession.delegationBudget` clamps
    /// per-generation max tokens, tool-loop turns, and the budget-manager
    /// context window), and admission prices exactly the contract's
    /// position ceiling. No contract (resolution failed, or overflow made
    /// `derive` fail closed) → nil → conservative cap pricing.
    ///
    /// The eval-seam path (an agent target with a model override) runs
    /// `AgentSubagentRunner` with exactly this kind's budgets:
    /// `maxTokens = maxDelegateTokens` per generation and at most
    /// `maxDelegateTurns` iterations. With NO toolset the loop cannot append
    /// tool results, so the total context is bounded by
    /// seed + turns × maxDelegateTokens — a genuine ceiling. With a toolset,
    /// tool-result sizes are unbounded from here, so we return nil rather
    /// than guess.
    ///
    /// `budgets`/`agentToolSpecs` are resolved during permission/revalidation;
    /// admission runs after preparation, so the resolved values are seen.
    func admissionRequestEstimate() -> SubagentChildRequestEstimate? {
        if isDelegatedAgentTarget {
            // Delegated target: price EXACTLY the contract the dispatched
            // session enforces (`DelegatedRunContract` — response-token,
            // turn, and context-position ceilings, computed once at
            // `resolveAgentTarget` time and handed to the session by
            // `runDelegated`). One value for enforcement and pricing means
            // the admission charge cannot drift from the run's reality.
            // nil before resolution — fail closed to cap pricing.
            guard let contract = delegatedContract else { return nil }
            return SubagentChildRequestEstimate(
                seedCharacters: nil,
                maxOutputTokens: nil,
                enforcedPositionCeiling: contract.contextPositions
            )
        }
        guard agentToolSpecs.isEmpty else { return nil }
        let normalized = budgets.normalized
        let perTurn = normalized.maxDelegateTokens
        let turns = max(1, normalized.maxDelegateTurns)
        guard perTurn > 0 else { return nil }
        let (total, overflow) = perTurn.multipliedReportingOverflow(by: turns)
        guard !overflow else { return nil }
        return SubagentChildRequestEstimate(
            seedCharacters: input.count,
            maxOutputTokens: total
        )
    }
    /// The cancellation-audited subset of the target agent's enabled tools,
    /// resolved at `resolveModel` time. Empty for agents with no tools
    /// enabled and when none of the enabled tools expose cooperative
    /// abort-and-drain ownership for spawned execution.
    private var agentToolSpecs: [Tool] = []
    /// The target agent's user-set temperature override (agent mode only;
    /// `nil` keeps the model bundle's own generation defaults).
    private var temperature: Float?
    private var targetMaxTokens: Int?
    private var generationSettings: AgentGenerationSettings?
    /// The residency plan resolved at `resolveModel` time (reject-before-evict),
    /// consumed by `makeHandoff()`. `.none` when no swap is needed.
    private var residencyPlan: ResidencyPlan = .none
    /// Exact parent model captured from the launching turn. Post-admission
    /// re-resolution must keep the same parent identity instead of falling
    /// back to every chat-owned process resident.
    private var invokingParentModelName: String?
    /// Snapshot resolved before model lookup. `.deny` is rejected immediately;
    /// `.ask` is handled by `permission` unless the caller already owns one
    /// approval for this run.
    private var resolvedPermissionPolicy: SubagentPermissionPolicy = .ask

    /// Scheduler inspection after `resolveModel`: lets the outer
    /// reject-before-load phase aggregate RAM requirements and choose one
    /// shared handoff for a canonical local-model group. Internal only; the
    /// public spawn contract remains the resolved model + result envelope.
    var preparedResidencyPlan: ResidencyPlan { residencyPlan }

    /// Re-resolve the local residency decision after the run has acquired its
    /// process-wide local scheduling lease. Preparation intentionally happens
    /// before that wait so every target can be rejected before the first
    /// unload, but resident models, RAM pressure, and the user's handoff/RAM
    /// settings can change while the run is queued. The scheduler must
    /// therefore use this current decision for both capacity and the one
    /// group-owned handoff instead of replaying the preparation snapshot.
    func refreshedResidencyPlanAfterAdmission(
        for resolved: ResolvedModel
    ) async throws -> ResidencyPlan {
        guard resolved.isLocal else { return .none }

        // Eval runs deliberately bypass production residency. A production
        // local row never reaches this branch with a model override.
        if modelOverride != nil { return residencyPlan }

        residencyPlan = try await SubagentResidency.refreshedPlan(
            for: resolved,
            invokingParentModelName: invokingParentModelName,
            idleWaitSeconds: budgets.normalized.maxElapsedSeconds,
            deniedMessage: residencyDeniedMessage
        )
        return residencyPlan
    }

    /// Entry point for a local agent. The optional `modelOverride`
    /// is the eval seam. `agentName` pre-seeds the human label so the live
    /// feed title (captured before `resolveModel` runs) shows the agent's
    /// name instead of its UUID; `resolveModel` still overwrites it with the
    /// authoritative resolved name.
    init(
        agentID: UUID,
        agentName: String? = nil,
        input: String,
        modelOverride: String? = nil,
        permissionPreauthorized: Bool = false,
        continueSessionId: UUID? = nil,
        workspaceMode: DelegationWorkspaceMode? = nil,
        workflowStep: WorkflowStep? = nil
    ) {
        self.target = .agent(id: agentID)
        self.input = input
        self.modelOverride = modelOverride
        self.permissionPreauthorized = permissionPreauthorized || workflowStep != nil
        self.continueSessionId = continueSessionId
        self.workspaceMode = workspaceMode
        self.workflowStep = workflowStep
        if let agentName, !agentName.isEmpty {
            self.resolvedAgentName = agentName
        }
    }

    /// Entry point for a teammate's shared workspace agent.
    /// `agentName` pre-seeds the feed title (roster / pairing name); the
    /// resolver re-reads it. There is no eval model seam: the host picks the
    /// model.
    init(
        workspaceAgent ref: WorkspaceAgentRef,
        agentName: String? = nil,
        input: String,
        permissionPreauthorized: Bool = false,
        continueSessionId: UUID? = nil,
        workspaceMode: DelegationWorkspaceMode? = nil,
        workflowStep: WorkflowStep? = nil
    ) {
        self.target = .workspaceAgent(ref)
        self.input = input
        self.modelOverride = nil
        self.permissionPreauthorized = permissionPreauthorized || workflowStep != nil
        self.continueSessionId = continueSessionId
        self.workspaceMode = workspaceMode
        self.workflowStep = workflowStep
        if let agentName, !agentName.isEmpty {
            self.resolvedAgentName = agentName
        }
    }

    /// The workspace ref for a `.workspaceAgent` target, else nil.
    var workspaceTargetRef: WorkspaceAgentRef? {
        if case .workspaceAgent(let ref) = target { return ref }
        return nil
    }

    /// Human label of the spawn target for error/result copy: the resolved
    /// agent name (or the requested name pre-resolve).
    private var targetLabel: String {
        switch target {
        case .agent(let id): return resolvedAgentName.isEmpty ? id.uuidString : resolvedAgentName
        case .workspaceAgent(let ref):
            return resolvedAgentName.isEmpty
                ? OsaurusRouterWorkspacePerson.shortWallet(ref.agentAddress) : resolvedAgentName
        }
    }

    /// Retained for the shared `SubagentResidency.resolve` signature. The
    /// handoff toggle no longer refuses a different local model — OFF means
    /// "run without the unload/reload sequence" — so this copy is not thrown.
    private var residencyDeniedMessage: String {
        switch target {
        case .agent:
            return
                "Delegating to a different local agent requires \"Swap local models for subagents\" "
                + "enabled in Settings → Agents → Delegation (so the chat model can unload to make room)."
        case .workspaceAgent:
            // Never thrown: a workspace run touches no local residency.
            return "Workspace agent runs do not use local model residency."
        }
    }

    /// Feed / activity title: "Delegated to X" (plus "(workspace)" for a
    /// teammate's agent).
    var feedTitle: String {
        switch target {
        case .agent: return "Delegated to \(targetLabel)"
        case .workspaceAgent: return "Delegated to \(targetLabel) (workspace)"
        }
    }

    /// Production agent targets run as TRUE delegation: a real dispatched
    /// chat session under the target agent's own settings (see
    /// `AgentDelegationDispatcher`). Only the eval seam (`modelOverride`)
    /// keeps the deterministic in-memory runner.
    var isDelegatedAgentTarget: Bool {
        if case .agent = target { return modelOverride == nil }
        return false
    }

    /// A teammate's shared workspace agent: always a dispatched (Mode 2)
    /// session on the host — there is no in-memory runner path for it.
    var isWorkspaceTarget: Bool { workspaceTargetRef != nil }

    /// The permission kind that gates this target: `spawn` for a local
    /// agent, `spawn_workspace` for a teammate's shared agent (separate
    /// default and Settings control — see `SubagentPermissionDefaults`).
    var permissionKindId: String {
        isWorkspaceTarget ? SubagentPermissionDefaults.workspaceSpawnKindId : capability.id
    }


    func resolveModel(_ scope: SubagentScope) async throws -> ResolvedModel {
        let resolved = try await resolveCurrentModel(scope)
        if permissionPreauthorized {
            // The caller owns the one interactive permission gate, but the
            // prepared child still needs a current authority snapshot for the
            // post-admission execution boundary.
            executionAuthority = await authoritySnapshot(for: scope)
        } else if approvalAuthority == nil {
            approvalAuthority = await authoritySnapshot(for: scope)
        }
        return resolved
    }

    private func resolveCurrentModel(_ scope: SubagentScope) async throws -> ResolvedModel {
        let resolved = try await resolveTarget(scope)
        resolvedModelName = resolved.name
        return resolved
    }

    private func resolveTarget(_ scope: SubagentScope) async throws -> ResolvedModel {
        invokingParentModelName = scope.parentModelName
        let config = SubagentConfigurationStore.snapshot()
        // Per-agent allow-lists: the Default / main chat uses its own pools
        // (edited in Settings → Subagents); a custom agent uses its own
        // lists (its Subagents tab), resolved from the launching agent (`scope`).
        // There is no global master switch.
        let isDefault = scope.agentId == Agent.defaultId
        // One launching-agent lookup feeds the per-agent spawn allow-lists,
        // permission, and budgets (Default / main chat → global config).
        let settings = await MainActor.run {
            AgentManager.shared.agent(for: scope.agentId)?.settings
        }

        // Deny is resolved before target/provider/model work. Ask remains a
        // real interactive gate in `permission` (one card per run). A
        // teammate's shared agent is gated by its own kind
        // (`spawn_workspace`, default Ask) — the run leaves this Mac.
        self.resolvedPermissionPolicy = SubagentToolVisibility.effectivePermission(
            capabilityId: permissionKindId,
            isDefault: isDefault,
            config: config,
            settings: settings
        )
        if resolvedPermissionPolicy == .deny {
            throw SubagentError.denied(
                isWorkspaceTarget
                    ? "Delegating to shared (workspace) agents is denied by this agent's permission settings."
                    : "Spawning is denied by this agent's permission settings."
            )
        }

        self.budgets = SubagentToolVisibility.effectiveBudgets(
            isDefault: isDefault,
            config: config,
            settings: settings,
            sharedParallelLimit: SpawnBatchConcurrencyContract.configuredLimit(
                for: ServerRuntimeSettingsStore.snapshot()
            )
        )
        if let workflowStep {
            budgets.maxElapsedSeconds = min(budgets.maxElapsedSeconds, max(1, workflowStep.maxElapsedSeconds))
        }

        switch target {
        case .agent(let agentID):
            return try await resolveAgentTarget(
                agentID,
                scope: scope,
                isDefault: isDefault,
                config: config,
                settings: settings
            )
        case .workspaceAgent(let ref):
            return try await resolveWorkspaceAgentTarget(
                ref,
                scope: scope,
                isDefault: isDefault,
                config: config,
                settings: settings
            )
        }
    }

    /// A teammate's shared workspace agent: gate the
    /// launcher's workspace allow-list, then resolve a placeholder
    /// `ResolvedModel(isLocal: false)` from DURABLE state only (pairing's last
    /// known host model, else a fixed label). Deliberately no relay call here:
    /// this runs before the permission gate, and a declined spawn must never
    /// probe. Liveness is probed when `run` dispatches
    /// (`BackgroundTaskManager.dispatchChat` → `WorkspaceAgentRunClient.prepare`),
    /// and a miss surfaces as `SubagentError.unavailable` in the tool result.
    /// No residency plan (`.none` → `.remote` admission, passthrough handoff)
    /// and no `DelegatedRunContract` — the host enforces its own budgets.
    private func resolveWorkspaceAgentTarget(
        _ ref: WorkspaceAgentRef,
        scope: SubagentScope,
        isDefault: Bool,
        config: SubagentConfiguration,
        settings: AgentSettings?
    ) async throws -> ResolvedModel {
        let allowed = SubagentToolVisibility.effectiveSpawnableWorkspaceAgents(
            isDefault: isDefault,
            config: config,
            perAgentEnabled: settings?.spawnDelegationEnabled ?? false,
            perAgentTargets: settings?.spawnableWorkspaceAgents ?? []
        )
        guard
            SubagentToolVisibility.spawnWorkspaceAgentAllowed(
                ref,
                isDefault: isDefault,
                config: config,
                perAgentTargets: allowed
            )
        else {
            throw SubagentError.denied(
                Self.notSpawnableMessage(
                    kind: "Workspace agent",
                    name: ref.agentAddress,
                    isDefault: isDefault
                )
            )
        }
        let (name, pinnedModel, isOwn, workspaceName, ownerName) = await MainActor.run {
            (
                AgentTargetResolver.displayName(for: ref),
                RemoteAgentManager.shared
                    .remoteAgent(forAddress: ref.agentAddress, workspaceId: ref.workspaceId)?
                    .model?.trimmingCharacters(in: .whitespacesAndNewlines),
                WorkspaceRosterStore.shared.isHostedHere(address: ref.agentAddress),
                AgentTargetResolver.workspaceName(for: ref),
                WorkspaceRosterStore.shared
                    .agent(forAddress: ref.agentAddress, workspaceId: ref.workspaceId)?
                    .owner?.friendlyName
            )
        }
        self.resolvedWorkspaceName = workspaceName
        self.resolvedOwnerName = ownerName
        // One of this instance's own shared agents is a LOCAL agent; running
        // it over the relay would loop back through our own host.
        guard !isOwn else {
            throw SubagentError.denied(
                "'\(name)' is one of this Osaurus's own agents; spawn it as a local agent instead."
            )
        }
        self.resolvedAgentName = name
        self.resolvedAgentId = nil
        self.systemPrompt = ""
        self.agentToolSpecs = []
        self.temperature = nil
        self.targetMaxTokens = nil
        self.generationSettings = nil
        self.residencyPlan = .none
        self.delegatedContract = nil
        self.minimumAdmissionContextPositions = nil
        self.admissionContextWasMemoryFitted = false
        return ResolvedModel(
            name: (pinnedModel?.isEmpty == false ? pinnedModel : nil) ?? Self.workspaceHostModelLabel,
            id: nil,
            isLocal: false
        )
    }

    /// Placeholder run-model label for a workspace target whose host model is
    /// not yet known locally (the host reports it on the first live run).
    static let workspaceHostModelLabel = "workspace-host"

    /// A local agent: gate the agent allow-list, resolve the agent (its
    /// system prompt becomes the seed system message), and resolve its model
    /// through the shared precedence (eval seam → per-agent override → the
    /// target agent's own model) + live residency decision. A target locked
    /// to its model skips the per-agent override.
    private func resolveAgentTarget(
        _ agentID: UUID,
        scope: SubagentScope,
        isDefault: Bool,
        config: SubagentConfiguration,
        settings: AgentSettings?
    ) async throws -> ResolvedModel {
        guard agentID != scope.agentId else {
            throw SubagentError.denied(
                "An agent cannot spawn itself. Choose a different configured agent."
            )
        }
        // The built-in Default agent owns the orchestrator/configure
        // surface (`osaurus_*` writes)
        // and is deliberately barred from external dispatch
        // (`rejectBuiltInForExternalSurface`). A delegated child running AS
        // the Default agent would hand that surface to model-generated input,
        // so it is never a valid spawn target regardless of allow-list edits.
        guard agentID != Agent.defaultId else {
            throw SubagentError.denied(
                "The built-in Default agent cannot be spawned. Choose a custom configured agent."
            )
        }

        let perAgentTargets = settings?.spawnableAgentIDs ?? []
        let allowedAgentTargets =
            SubagentToolVisibility.effectiveSpawnableAgents(
                isDefault: isDefault,
                config: config,
                perAgentEnabled: settings?.spawnDelegationEnabled ?? false,
                perAgentTargets: perAgentTargets
            )
        guard
            SubagentToolVisibility.spawnTargetAllowed(
                agentID,
                isDefault: isDefault,
                config: config,
                perAgentTargets: allowedAgentTargets
            )
        else {
            throw SubagentError.denied(
                Self.notSpawnableMessage(
                    kind: "Agent",
                    name: agentID.uuidString,
                    isDefault: isDefault
                )
            )
        }

        let agent = await MainActor.run {
            AgentManager.shared.agent(for: agentID)
        }
        guard let agent else {
            throw SubagentError.unavailable("Agent '\(agentID.uuidString)' not found.", reason: .agentMissing)
        }
        self.resolvedAgentName = agent.name
        self.resolvedAgentId = agent.id
        // These values belong to one target-agent snapshot, taken by the
        // main-actor lookup above rather than re-read across later awaits.
        self.temperature = agent.temperature
        self.targetMaxTokens = agent.maxTokens
        self.generationSettings = agent.generationSettings
        // The persona's tool policy rides along with its prompt + model
        // (the design contract: a subagent IS the agent, bounded). Tool
        // EXECUTION still flows through `ToolRegistry.execute`, so per-tool
        // permission gates apply exactly as they do in a direct chat with
        // this agent.
        self.agentToolSpecs = await MainActor.run {
            Self.agentChildToolSpecs(agentId: agent.id)
        }
        // Child seed system prompt mirrors the agent's direct-chat
        // composition at the sections a bounded child can honor: persona
        // plus the `## Knowledge` grant manifest when the child's schema
        // actually carries knowledge tools (same gate as the chat composer:
        // resolved tools + non-empty grants). Spawn/orchestrator
        // sections never apply to a child.
        let childToolNames = Set(self.agentToolSpecs.map { $0.function.name })
        let knowledgeSection: String? = await MainActor.run {
            guard
                !childToolNames.isDisjoint(with: SystemPromptComposer.knowledgeToolNames)
            else { return nil }
            let grants = AgentManager.shared
                .effectiveKnowledgeCollections(for: agent.id)
                .map(\.grantDescriptor)
            guard !grants.isEmpty else { return nil }
            return SystemPromptTemplates.knowledgeGuidance(collections: grants)
        }
        // Same gate as the composer's custom-agent path: the schema snapshot
        // only when `dbEnabled` and `db_*` survived into the child's schema.
        // When the toggle is on but the tools did not survive, say so once,
        // so the child does not hunt for its database under other names.
        let targetDBEnabled = await MainActor.run {
            AgentManager.shared.effectiveCapabilities(for: agent.id).dbEnabled
        }
        let databaseSection = Self.childDatabaseSection(
            dbEnabled: targetDBEnabled,
            childToolNames: childToolNames,
            schemaSnapshot: { SystemPromptComposer.renderSchemaSnapshot(agentId: agent.id) }
        )
        self.systemPrompt = Self.childSystemPrompt(
            persona: agent.systemPrompt,
            knowledgeSection: knowledgeSection,
            databaseSection: databaseSection
        )
        // One shared path for precedence (eval seam → per-agent `spawn` override
        // → the target agent's own model), fail-closed override availability,
        // and the live residency decision (reject-before-evict). The override
        // is read from the LAUNCHING agent (`scope.agentId`); the default is
        // used only when no override is configured.
        let targetAgentId = agent.id
        let targetIsLocked = await MainActor.run {
            AgentManager.shared.lockedModel(for: targetAgentId) != nil
        }
        let resolved = try await SubagentModelResolution.resolve(
            capabilityId: capability.id,
            agentId: scope.agentId,
            evalModel: modelOverride,
            invokingParentModelName: scope.parentModelName,
            idleWaitSeconds: self.budgets.maxElapsedSeconds,
            deniedMessage: residencyDeniedMessage,
            unavailableMessage: "Agent '\(agent.name)' has no available model configured.",
            // A target locked to its model ignores the launcher's override.
            honorConfiguredOverride: !targetIsLocked,
            // Carry this exact model into the child so admission and execution
            // both honor the launcher's configured agent-target override. A
            // local model still downloading runs on its Cloud stand-in unless
            // the target is locked to it.
            defaultModel: { LocalSetupBridge.runModel(forAgent: targetAgentId) }
        )
        self.residencyPlan = resolved.decision.plan
        if isDelegatedAgentTarget {
            // Same window resolution the dispatched chat session performs —
            // bundle window ∩ the agent's cap ∩ the global cap — tightened into the
            // enforced delegated contract. Reservations are measured from
            // what the dispatched session ACTUALLY runs, not proxies: the
            // wrapped delegated prompt (`delegatedPrompt` — the exact seed
            // `dispatchChat` sends), the composed chat system prompt for
            // the target agent, and the composer's own tool-schema token
            // reservation (the same values the child's budget manager
            // reserves). Execution mode mirrors the dispatched session's:
            // sandbox when the agent has autonomous exec, else none.
            let window = await AgentLoopBudget.resolveContextWindow(
                modelId: resolved.model,
                agentContextLengthCap: agent.generationSettings?.contextLengthCap)
            let activeChatFolder = ChatExecutionContext.currentFolderRoot
            let resolvedChildFolder: DelegatedWorkingFolder? = await MainActor.run {
                let own = AgentManager.shared.workingFolder(for: targetAgentId).map {
                    DelegatedWorkingFolder(bookmark: $0.bookmark, path: $0.path)
                }
                let launcher = self.launcherWorkingFolder(
                    activeChatFolder: activeChatFolder, launcherAgentId: scope.agentId)
                return AgentDelegationDispatcher.resolveChildWorkingFolder(
                    targetFolder: own,
                    launcherFolder: launcher
                ).folder
            }
            let admissionExecutionMode = await Self.resolveAdmissionExecutionMode(
                childFolder: resolvedChildFolder,
                autonomousEnabled: agent.autonomousExec?.enabled ?? false
            )
            let dispatchedPrompt = AgentDelegationDispatcher.delegatedPrompt(
                input: input,
                workingFolderPath: resolvedChildFolder?.path,
                workspaceMode: workspaceMode
            )
            let composed = await SystemPromptComposer.composeChatContext(
                ComposeRequest(
                    agentId: agent.id,
                    executionMode: admissionExecutionMode,
                    model: resolved.model,
                    query: dispatchedPrompt,
                    forceCodeOnlyWorkspace: workspaceMode == .code
                )
            )
            self.delegatedContract = DelegatedRunContract.derive(
                seedCharacters: dispatchedPrompt.count,
                systemPromptCharacters: composed.prompt.count,
                toolSchemaTokens: composed.toolTokens,
                budgets: budgets,
                toolEnabled: !composed.tools.isEmpty,
                resolvedContextWindow: window
            )
            self.admissionContextWasMemoryFitted = false
            var firstRoundBudgets = budgets
            firstRoundBudgets.maxDelegateTurns = 1
            self.minimumAdmissionContextPositions = DelegatedRunContract.derive(
                seedCharacters: dispatchedPrompt.count,
                systemPromptCharacters: composed.prompt.count,
                toolSchemaTokens: composed.toolTokens,
                budgets: firstRoundBudgets,
                toolEnabled: !composed.tools.isEmpty,
                resolvedContextWindow: window
            )?.contextPositions
        }
        return ResolvedModel(
            name: resolved.model,
            id: resolved.installedModelID,
            isLocal: resolved.decision.isLocal
        )
    }

    func permission(_ scope: SubagentScope, _ resolved: ResolvedModel) async -> SubagentDecision {
        if permissionPreauthorized {
            return .allow
        }
        let argumentsJSON = approvalArgumentsJSON(resolvedModel: resolved.name)
        return await SpawnPermissionGate.authorize(
            scope: scope,
            policy: resolvedPermissionPolicy,
            toolName: toolName,
            description: permissionDescription,
            argumentsJSON: argumentsJSON,
            permissionKindIds: [permissionKindId]
        )
    }

    func revalidateAfterPermission(
        _ scope: SubagentScope,
        approved resolved: ResolvedModel
    ) async throws -> ResolvedModel {
        // A caller that owns the approval performs its own authority check
        // before execution; do not add a duplicate child boundary there.
        guard !permissionPreauthorized else { return resolved }
        guard let approvedAuthority = approvalAuthority else {
            throw SubagentError.denied(
                "Spawn authorization state was not captured. No subagent was started."
            )
        }

        let afterPermission = await authoritySnapshot(for: scope)
        guard Self.matchesApprovedAuthority(
            approvedAuthority,
            current: afterPermission
        ) else {
            throw SubagentError.denied(
                "Spawn settings, launcher, or target agent changed while approval was open. "
                    + "No subagent was started; review the current Subagents settings and retry."
            )
        }

        let currentResolved = try await resolveCurrentModel(scope)
        let afterResolution = await authoritySnapshot(for: scope)
        guard afterResolution == afterPermission,
            currentResolved == resolved
        else {
            throw SubagentError.denied(
                "Spawn settings, target, or resolved model changed after approval. "
                    + "No subagent was started; review the current Subagents settings and retry."
            )
        }
        executionAuthority = afterResolution
        return currentResolved
    }

    func validateExecutionAuthority(
        _ scope: SubagentScope,
        resolved: ResolvedModel
    ) async throws {
        guard let approved = executionAuthority else {
            throw SubagentError.denied(
                "Spawn execution authority was not captured. No subagent was started."
            )
        }
        let current = await authoritySnapshot(for: scope)
        guard current == approved else {
            throw SubagentError.denied(
                "Spawn settings, launcher, or target agent changed before execution. "
                    + "No subagent was started; review the current Subagents settings and retry."
            )
        }
    }

    private func authoritySnapshot(
        for scope: SubagentScope
    ) async -> AuthoritySnapshot {
        // Capture configuration plus Spawn-scoped monotonic revisions in one
        // linearizable read. A cold load must not look like a mutation.
        let storeSnapshot =
            SubagentConfigurationStore
                .snapshotWithSpawnAuthorityRevisions()
        let configuration = storeSnapshot.configuration
        let isDefault = scope.agentId == Agent.defaultId
        let targetAgentID: UUID? = {
            guard case .agent(let id) = target else { return nil }
            return id
        }()
        let pair = await MainActor.run {
            let launcher = AgentManager.shared.spawnAuthoritySnapshot(
                for: scope.agentId
            )
            let target = targetAgentID.map {
                AgentManager.shared.spawnAuthoritySnapshot(for: $0)
            }
            return (
                launcher: launcher,
                target: target
            )
        }

        let effectivePermission = SubagentToolVisibility.effectivePermission(
            capabilityId: permissionKindId,
            isDefault: isDefault,
            config: configuration,
            settings: pair.launcher.agent?.settings
        )
        let sharedParallelLimit =
            SpawnBatchConcurrencyContract.configuredLimit(
                for: ServerRuntimeSettingsStore.snapshot()
            )

        return AuthoritySnapshot(
            configurationRevision: SpawnConfigurationAuthorityRevision(
                shared: storeSnapshot.spawnSharedRevision,
                defaultLauncher:
                    isDefault
                    ? storeSnapshot.spawnDefaultRevision
                    : nil
            ),
            launcher: SpawnLauncherAuthority(
                id: scope.agentId,
                isDefault: isDefault,
                configuration: configuration,
                agent: pair.launcher.agent,
                sharedParallelLimit: sharedParallelLimit
            ),
            target: pair.target?.agent.map(SpawnTargetAuthority.init),
            launcherAgentRevisions: pair.launcher.revisions,
            targetAgentRevision: pair.target?.revisions.target,
            isDefaultLauncher: isDefault,
            effectivePermission: effectivePermission
        )
    }

    private static func matchesApprovedAuthority(
        _ approved: AuthoritySnapshot,
        current: AuthoritySnapshot
    ) -> Bool {
        guard approved.launcher == current.launcher,
            approved.target == current.target,
            approved.launcherAgentRevisions.launcher
                == current.launcherAgentRevisions.launcher,
            approved.targetAgentRevision == current.targetAgentRevision,
            approved.isDefaultLauncher == current.isDefaultLauncher,
            approved.configurationRevision.shared
                == current.configurationRevision.shared
        else { return false }

        // Direct approval may legitimately persist Ask → Always Allow exactly
        // once. The Default launcher writes that policy to the shared store,
        // advancing only its scoped Spawn generation. A custom launcher writes
        // the policy to its own Agent; `SpawnLauncherAuthority` deliberately
        // excludes that permission field, so no shared-store generation moves.
        if approved.effectivePermission == .ask,
            current.effectivePermission == .alwaysAllow
        {
            if approved.isDefaultLauncher {
                guard let approvedDefault =
                    approved.configurationRevision.defaultLauncher,
                    let currentDefault =
                        current.configurationRevision.defaultLauncher
                else { return false }
                return approvedDefault < UInt64.max
                    && currentDefault == approvedDefault + 1
            }
            return current.configurationRevision.defaultLauncher
                == approved.configurationRevision.defaultLauncher
                && approved.launcherAgentRevisions.permission < UInt64.max
                && current.launcherAgentRevisions.permission
                    == approved.launcherAgentRevisions.permission + 1
        }
        return current.configurationRevision.defaultLauncher
            == approved.configurationRevision.defaultLauncher
            && current.launcherAgentRevisions.permission
                == approved.launcherAgentRevisions.permission
            && current.effectivePermission == approved.effectivePermission
    }

    private var toolName: String { SubagentCapabilityRegistry.spawnAgentToolName }

    /// One-line permission prompt: "Let this agent delegate a task to X?"
    /// Plain "delegate"/"subagent" vocabulary, naming the target so the user
    /// knows who runs it (and where, for a teammate's agent).
    var permissionDescription: String {
        switch target {
        case .agent:
            return "Let this agent delegate a task to \(targetLabel)?"
        case .workspaceAgent:
            // Name the owner and workspace and say where the cost lands: the
            // run leaves this Mac and spends that workspace's pool on the
            // teammate's side.
            var qualifiers: [String] = []
            if let owner = resolvedOwnerName, !owner.isEmpty { qualifiers.append("shared by \(owner)") }
            if let workspace = resolvedWorkspaceName, !workspace.isEmpty {
                qualifiers.append("in \(workspace)")
            }
            let who =
                qualifiers.isEmpty
                ? targetLabel : "\(targetLabel) (\(qualifiers.joined(separator: " ")))"
            return "Let this agent delegate a task to \(who)? It runs on the teammate's Mac and spends "
                + "that workspace's pool."
        }
    }

    private func approvalArgumentsJSON(resolvedModel: String) -> String {
        let targetType: String
        let targetValue: String
        var extra: [String: Any] = [:]
        switch target {
        case .agent(let id):
            targetType = "agent"
            targetValue = id.uuidString
        case .workspaceAgent(let ref):
            targetType = "workspace_agent"
            targetValue = ref.agentAddress
            extra["agent_name"] = resolvedAgentName
            extra["workspace_id"] = ref.workspaceId
            if let workspaceName = resolvedWorkspaceName {
                extra["workspace"] = workspaceName
            }
            if let owner = resolvedOwnerName, !owner.isEmpty {
                extra["owner"] = owner
            }
            extra["runs_on"] = "teammate's Mac (spends the workspace pool)"
        }
        var payload: [String: Any] = [
            "target_type": targetType,
            "target": targetValue,
            "input": input,
            "resolved_model": resolvedModel,
        ]
        for (key, value) in extra { payload[key] = value }
        guard JSONSerialization.isValidJSONObject(payload),
            let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.sortedKeys]
            ),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }

    func makeHandoff() -> SubagentHandoff {
        SubagentResidency.handoff(for: residencyPlan)
    }

    func admissionClass(_ resolved: ResolvedModel) -> SubagentAdmissionClass {
        SubagentResidency.admissionClass(isLocal: resolved.isLocal, plan: residencyPlan)
    }

    func run(
        _ scope: SubagentScope,
        _ resolved: ResolvedModel,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        if let ref = workspaceTargetRef {
            return try await runWorkspaceDelegated(
                ref,
                resolved,
                parentSessionId: scope.sessionId,
                feed: feed,
                interrupt: interrupt
            )
        }
        if isDelegatedAgentTarget {
            return try await runDelegated(
                resolved,
                parentSessionId: scope.sessionId,
                scopeAgentId: scope.agentId,
                feed: feed,
                interrupt: interrupt
            )
        }
        feed.emitPhase("running", detail: resolved.name)
        let budgets = self.budgets.normalized
        let deadline = Date().addingTimeInterval(TimeInterval(budgets.maxElapsedSeconds))
        let started = Date()
        // Agent targets get their own `[Memory]` recall as the seed-user
        // prefix — the same recall the agent would receive in direct chat,
        // keyed to the target agent id and queried with the spawn input.
        let targetMemoryEnabled: Bool
        if let targetAgentId = resolvedAgentId {
            targetMemoryEnabled = await MainActor.run {
                !AgentManager.shared.effectiveMemoryDisabled(for: targetAgentId)
            }
        } else {
            targetMemoryEnabled = false
        }
        var memorySection: String?
        if targetMemoryEnabled, let targetAgentId = resolvedAgentId {
            memorySection = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: targetAgentId.uuidString, query: input)
            ).text
        }
        let seed = seedMessages(
            systemPrompt: systemPrompt,
            input: input,
            memorySection: memorySection
        )
        let sessionId = "spawn-\((resolvedAgentId ?? UUID()).uuidString)-\(UUID().uuidString)"
        // Worker share_artifact intercept: artifacts deposit under the PARENT
        // chat session id (`scope.sessionId`), which is where the parent tool
        // loop drains them from after this spawn returns.
        let artifactCounter = ToolCallCounter()
        let toolset = await Self.makeToolset(
            feed: feed,
            agentSpecs: agentToolSpecs,
            executionAgentId: Self.childToolExecutionAgentId(
                targetAgentId: resolvedAgentId,
                launcherAgentId: scope.agentId
            ),
            parentSessionId: scope.sessionId,
            artifactCounter: artifactCounter
        )
        let maxTurns = Self.effectiveMaxTurns(
            configured: budgets.maxDelegateTurns,
            hasToolset: toolset != nil
        )

        // Knowledge tools inside the child resolve grants + curator role against
        // the TARGET agent (isolation), not the launcher identity that owns the
        // surrounding model run, admission, handoff, and usage accounting.
        let result = try await ChatExecutionContext.$knowledgeGrantAgentIdOverride
            .withValue(resolvedAgentId)
        {
            try await AgentSubagentRunner.run(
                modelName: resolved.name,
                seedMessages: seed,
                maxTokens: budgets.maxDelegateTokens,
                admissionPositionLimit: admissionRequestEstimate()?.boundedPositionBudget(),
                maxIterations: maxTurns,
                deadline: deadline,
                sessionId: sessionId,
                temperature: temperature,
                agentMaxTokens: targetMaxTokens,
                generationSettings: generationSettings,
                enableThinking: scope.enableThinking(forDelegatedModel: resolved.name),
                reasoningEffort: scope.reasoningEffort(forDelegatedModel: resolved.name),
                speculativeDecoding: scope.speculativeDecoding(forDelegatedModel: resolved.name),
                keepCacheInRAM: scope.keepCacheInRAM(forDelegatedModel: resolved.name),
                expertOffload: scope.expertOffload(forDelegatedModel: resolved.name),
                    isInterrupted: { interrupt.isInterrupted },
                toolset: toolset,
                onProgress: { [feed] tokens, tokensPerSecond in
                    // Live "generating" row: coalesced in place by the feed, so
                    // long generations show advancing tokens + tok/s.
                    var detail = tokens == 1 ? "1 token" : "\(tokens) tokens"
                    if let tokensPerSecond {
                        detail += String(format: " · %.1f tok/s", tokensPerSecond)
                    }
                    feed.emitProgress("generating", step: tokens, detail: detail)
                },
                onChannelDelta: { [feed] delta in
                    switch delta {
                    case .reasoning(let fragment):
                        feed.emitStreamDelta(
                            kind: .reasoning,
                            title: "reasoning",
                            delta: fragment
                        )
                    case .content(let fragment):
                        feed.emitStreamDelta(
                            kind: .response,
                            title: "response",
                            delta: fragment
                        )
                    }
                }
            )
        }
        let elapsed = Date().timeIntervalSince(started)

        switch result.exit {
        case .finalResponse, .endedBySurface:
            let digest = (result.digest ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digest.isEmpty else {
                throw SubagentError.executionFailed(
                    message: "Subagent '\(targetLabel)' finished without producing a result.",
                    retryable: true,
                    reason: .noReply
                )
            }
            let capped =
                digest.count > Self.digestMaxChars
                ? String(digest.prefix(Self.digestMaxChars)) + "\n[digest truncated]"
                : digest
            var payload: [String: Any] = [
                "kind": "spawn_result",
                "model": resolved.name,
                "summary": capped,
                "iterations": result.iterations,
                "elapsed_seconds": elapsed,
                "handoff": residencyPlan.shouldUnload,
                // Which delegation residency mode ran (the swap handoff adds
                // `handoff_sequence` / `handoff_summary` on top of this).
                "residency_mode": residencyPlan.mode,
            ]
            if case .agent = target {
                payload["agent"] = resolvedAgentName
                payload["agent_id"] = resolvedAgentId?.uuidString ?? NSNull()
            }
            // Compact count only — the typed artifacts travel through
            // `SpawnArtifactCollector`, never through this model-visible
            // payload. Grounds the parent's "I shared N files" phrasing.
            if artifactCounter.current > 0 {
                payload["artifacts_shared"] = artifactCounter.current
            }

            // Usage + context-saved accounting: what the worker consumed vs
            // what the digest costs the parent — the measurable "context
            // saved" per delegation.
            let usage = result.usage
            var usageDict: [String: Any] = [
                "prompt_tokens": usage.promptTokens,
                "completion_tokens": usage.completionTokens,
                "total_tokens": usage.promptTokens + usage.completionTokens,
            ]
            if let tps = usage.tokensPerSecond {
                usageDict["tokens_per_second"] = (tps * 10).rounded() / 10
            }
            payload["usage"] = usageDict
            let workerTokens = usage.promptTokens + usage.completionTokens
            let digestTokens = TokenEstimator.estimate(capped)
            payload["context"] = [
                "worker_tokens": workerTokens,
                "digest_tokens": digestTokens,
                "context_saved_tokens": max(0, workerTokens - digestTokens),
            ]
            // Record the clean run for distillation under the TARGET agent:
            // spawned work accumulates in the same memory the seed recalls
            // from, so an agent's delegated tasks build its episodes exactly
            // like its direct chats. Only clean agent runs buffer — failed /
            // cancelled exits threw above. Gated on the target's own memory
            // enablement.
            // Routed through the delegated recorder so the spawn never
            // re-points the target agent's active conversation.
            await Self.recordCleanRun(
                targetMemoryEnabled: targetMemoryEnabled,
                resolvedAgentId: resolvedAgentId,
                input: input,
                digest: capped,
                sessionId: sessionId,
                recorder: memoryRecorder
            )
            return SubagentResult(payload: payload, summary: capped)
        case .cancelled:
            throw Self.cancelError(
                cause: result.cancelCause,
                label: targetLabel,
                maxElapsedSeconds: budgets.maxElapsedSeconds
            )
        case .iterationCapReached:
            throw SubagentError.iterationCap(
                "Subagent '\(targetLabel)' used all \(maxTurns) turns without a result."
            )
        case .toolRejected:
            throw SubagentError.toolRejected(
                "Subagent '\(targetLabel)' attempted unavailable child tool use."
            )
        case .overBudget:
            throw SubagentError.overBudget(
                "Subagent '\(targetLabel)' exceeded its context budget. Pass shorter input."
            )
        case .emptyResponseExhausted:
            throw SubagentError.emptyExhausted(
                "Subagent '\(targetLabel)' returned empty output after tool execution; the task may be incomplete."
            )
        case .lengthExhausted:
            throw SubagentError.executionFailed(
                message: "Subagent '\(targetLabel)' reached its output-token limit before producing a result.",
                retryable: false,
                reason: .outputTokens
            )
        case .truncatedToolCallExhausted:
            throw SubagentError.executionFailed(
                message:
                    "Subagent '\(targetLabel)' repeatedly reached its output limit inside a tool call.",
                retryable: false,
                reason: .outputTokens
            )
        case .repetitionLoopExhausted:
            throw SubagentError.executionFailed(
                message: "Subagent '\(targetLabel)' got stuck repeating itself.",
                retryable: false,
                reason: .repetition
            )
        case .incompleteReasoningExhausted:
            throw SubagentError.executionFailed(
                message: "Subagent '\(targetLabel)' ended in reasoning without producing a visible result.",
                retryable: false,
                reason: .reasoningOnly
            )
        }
    }

    /// The folder a folder-less target inherits: the workflow step's choice,
    /// else the launcher's (`resolveLauncherWorkingFolder`).
    @MainActor
    private func launcherWorkingFolder(activeChatFolder: URL?, launcherAgentId: UUID) -> DelegatedWorkingFolder? {
        if let workflowStep { return workflowStep.launcherWorkingFolder }
        return Self.resolveLauncherWorkingFolder(
            activeChatFolder: activeChatFolder,
            agentFolder: AgentManager.shared.workingFolder(for: launcherAgentId)
        )
    }

    /// The launcher's working folder for a delegation: the active
    /// chat's bound folder first (reusing the saved agent bookmark when the
    /// standardized paths match), else the launching agent's saved Working Folder.
    static func resolveLauncherWorkingFolder(
        activeChatFolder: URL?,
        agentFolder: (bookmark: Data?, path: String?)?
    ) -> DelegatedWorkingFolder? {
        if let activeChatFolder {
            let chatPath = activeChatFolder.path
            if !chatPath.isEmpty {
                let standardizedChat = activeChatFolder.standardizedFileURL.path
                let standardizedSaved = agentFolder?.path.flatMap { path -> String? in
                    guard !path.isEmpty else { return nil }
                    return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
                }
                let matchingBookmark = (standardizedSaved == standardizedChat) ? agentFolder?.bookmark : nil
                return DelegatedWorkingFolder(bookmark: matchingBookmark, path: chatPath)
            }
        }
        if let agentFolder {
            let trimmed = agentFolder.path?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedPath = (trimmed?.isEmpty == false) ? trimmed : nil
            if agentFolder.bookmark != nil || normalizedPath != nil {
                return DelegatedWorkingFolder(bookmark: agentFolder.bookmark, path: normalizedPath)
            }
        }
        return nil
    }

    /// Resolve the execution mode used for admission pricing so `DelegatedRunContract`
    /// prices `.hostFolder` (matching `ExecutionContext.activateFolderContextIfNeeded`,
    /// which prefers the dispatch folder over the agent's default sandbox) when a
    /// readable folder will mount on the child.
    private static func resolveAdmissionExecutionMode(
        childFolder: DelegatedWorkingFolder?,
        autonomousEnabled: Bool
    ) async -> ExecutionMode {
        let fallback: ExecutionMode = autonomousEnabled ? .sandbox : .none
        guard let childFolder else { return fallback }
        if let bookmark = childFolder.bookmark,
            let url = FolderContextService.resolveSecurityScopedURL(from: bookmark),
            url.startAccessingSecurityScopedResource()
        {
            defer { url.stopAccessingSecurityScopedResource() }
            let ctx = await FolderContextService.shared.buildContext(from: url)
            return .hostFolder(ctx)
        }
        guard let path = childFolder.path, !path.isEmpty else { return fallback }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue,
            FileManager.default.isReadableFile(atPath: url.path)
        else { return fallback }
        let ctx = await FolderContextService.shared.buildContext(from: url)
        return .hostFolder(ctx)
    }

    /// TRUE delegation for production agent targets: dispatch a real
    /// persisted chat session of the target agent and await its terminal
    /// state. The child runs the target agent's normal chat loop and its
    /// own `settings.limits` (which `dispatchChat` pre-seeds), TIGHTENED by
    /// the enforced `DelegatedRunContract`: the session clamps its
    /// per-generation max tokens, tool-loop turns, and budget-manager
    /// context window to the contract admission priced.
    /// `maxElapsedSeconds` remains the wall-clock safety.
    ///
    /// Memory: the dispatched session IS a real chat session of the target
    /// agent, so its turns flow through the agent's ordinary memory pipeline;
    /// the legacy `recordCleanRun` delegated-turn buffer must not run too or
    /// the same exchange would distill twice.
    private func runDelegated(
        _ resolved: ResolvedModel,
        parentSessionId: String?,
        scopeAgentId: UUID,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        guard let targetAgentId = resolvedAgentId else {
            throw SubagentError.unavailable(
                "Agent target was not resolved before delegation.", reason: .agentMissing
            )
        }
        feed.emitPhase("running", detail: resolved.name)
        let budgets = self.budgets.normalized
        // The requester's folder is inherited when the target has none, so a
        // folder-less worker still reads inputs / writes deliverables where
        // the caller can `file_read` them. Prefer this chat's active folder
        // over the agent's global saved folder.
        let activeChatFolder = ChatExecutionContext.currentFolderRoot
        let launcherFolder: DelegatedWorkingFolder? = await MainActor.run {
            self.launcherWorkingFolder(activeChatFolder: activeChatFolder, launcherAgentId: scopeAgentId)
        }
        let outcome = try await AgentDelegationDispatcher.run(
            targetAgentId: targetAgentId,
            targetAgentName: resolvedAgentName,
            input: input,
            maxElapsedSeconds: budgets.maxElapsedSeconds,
            // The enforced delegated contract — the SAME values admission
            // priced. The dispatched session clamps its per-generation max
            // tokens, its tool-loop turns, and its budget-manager context
            // window to these (`ChatSession.delegationBudget`).
            maxResponseTokens: delegatedContract?.responseTokens,
            maxAssistantTurns: delegatedContract?.assistantTurns,
            maxContextPositions: delegatedContract?.contextPositions,
            model: resolved.name,
            feed: feed,
            interrupt: interrupt,
            parentSessionId: workflowStep == nil ? parentSessionId : nil,
            launcherWorkingFolder: launcherFolder,
            continueSessionId: continueSessionId,
            freshSessionId: freshSessionId,
            workspaceMode: workspaceMode
        )
        delegationOutcome = outcome
        let digest = outcome.finalText
        let capped =
            digest.count > Self.digestMaxChars
            ? String(digest.prefix(Self.digestMaxChars)) + "\n[digest truncated]"
            : digest
        feed.emitStreamDelta(kind: .response, title: "response", delta: capped)
        var payload: [String: Any] = [
            "kind": "spawn_result",
            "model": resolved.name,
            "agent": resolvedAgentName,
            "agent_id": targetAgentId.uuidString,
            "summary": capped,
            // The child's persisted chat session — openable from the target
            // agent's Recent Chats and from the background task's Open Chat,
            // and the handle for `continue` follow-ups.
            "session_id": outcome.sessionId.uuidString,
            "needs_input": outcome.needsInput,
            "delegated": true,
            "iterations": outcome.assistantTurns,
            "elapsed_seconds": outcome.elapsed,
            "handoff": residencyPlan.shouldUnload,
            "residency_mode": residencyPlan.mode,
        ]
        // Ephemeral-path parity: compact count only — the typed artifacts
        // were adopted into the parent's store and travel through
        // `SpawnArtifactCollector`, never through this model-visible payload.
        if outcome.artifactsShared > 0 {
            payload["artifacts_shared"] = outcome.artifactsShared
        }
        // `NEEDS INPUT:` is a prefix contract. A marker buried mid-text keeps
        // `needs_input` false but is flagged so the flag/text mismatch is
        // visible in the payload and the log instead of silently dropped.
        if AgentDelegationDispatcher.hasOffPrefixNeedsInputMarker(digest) {
            payload["needs_input_marker_off_prefix"] = true
            print(
                "[TextSubagentKind] worker \(resolvedAgentName) (\(outcome.sessionId.uuidString)) "
                    + "used NEEDS INPUT off-prefix; needs_input stays false")
        }
        // Deliverables: the files the child's session wrote (its file-change
        // journal, net of reverts), as paths the parent can `file_read` when
        // it needs the content instead of asking for it in the digest.
        let artifactPaths = await WorkerArtifactPaths.forSession(outcome.sessionId)
        if !artifactPaths.isEmpty {
            payload["artifact_paths"] = artifactPaths
        }
        // Usage parity with the ephemeral path: measured completion tokens +
        // throughput from the child's persisted turns, and the context-saved
        // accounting (child transcript estimate vs the digest the parent
        // actually pays for). Omitted rather than zeroed when the child
        // recorded no counts, so a missing measurement is visible.
        var usage: [String: Any] = [:]
        if let completionTokens = outcome.completionTokens {
            usage["completion_tokens"] = completionTokens
        }
        if let tps = outcome.tokensPerSecond {
            usage["tokens_per_second"] = (tps * 10).rounded() / 10
        }
        if !usage.isEmpty {
            payload["usage"] = usage
        }
        let digestTokens = TokenEstimator.estimate(capped)
        payload["context"] = [
            "worker_tokens_estimated": outcome.transcriptTokenEstimate,
            "digest_tokens": digestTokens,
            "context_saved_tokens": max(0, outcome.transcriptTokenEstimate - digestTokens),
        ]
        return SubagentResult(payload: payload, summary: capped)
    }

    /// Mode 2 delegation to a teammate's shared workspace agent: the
    /// dispatcher registers a real background task whose session carries the
    /// headless remote-agent binding, `dispatchChat` probes the host's
    /// liveness (feed phase "checking") and connects, and the host runs its
    /// own agent loop — only the final visible answer streams back. A refusal
    /// (offline, lapsed key, unshared, pool dry) is `SubagentError.unavailable`
    /// with the exact reason: the parent model sees it in this tool's result
    /// and re-plans; nothing in the prompt or schema changes.
    ///
    /// No `DelegatedRunContract`: the host enforces its own agent's limits.
    /// `maxElapsedSeconds` stays the client-side wall clock. No memory
    /// recording here — the child is the HOST's chat session, not ours.
    private func runWorkspaceDelegated(
        _ ref: WorkspaceAgentRef,
        _ resolved: ResolvedModel,
        parentSessionId: String?,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        feed.emitPhase("running", detail: "\(resolvedAgentName) via workspace relay")
        let budgets = self.budgets.normalized
        let outcome = try await AgentDelegationDispatcher.run(
            target: .workspace(ref),
            targetAgentName: resolvedAgentName,
            input: input,
            maxElapsedSeconds: budgets.maxElapsedSeconds,
            feed: feed,
            interrupt: interrupt,
            parentSessionId: workflowStep == nil ? parentSessionId : nil,
            continueSessionId: continueSessionId,
            freshSessionId: freshSessionId
        )
        delegationOutcome = outcome
        let digest = outcome.finalText
        let capped =
            digest.count > Self.digestMaxChars
            ? String(digest.prefix(Self.digestMaxChars)) + "\n[digest truncated]"
            : digest
        feed.emitStreamDelta(kind: .response, title: "response", delta: capped)
        // The model the host actually ran, when pairing learned it during
        // the run; else the placeholder resolved before dispatch.
        let hostModel = await MainActor.run {
            RemoteAgentManager.shared
                .remoteAgent(forAddress: ref.agentAddress, workspaceId: ref.workspaceId)?
                .model?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var payload: [String: Any] = [
            "kind": "spawn_result",
            "model": (hostModel?.isEmpty == false ? hostModel : nil) ?? resolved.name,
            "agent": resolvedAgentName,
            "workspace_agent": ref.agentAddress,
            "workspace_id": ref.workspaceId,
            "summary": capped,
            // Our client-side transcript of the host run (read-only), openable
            // from the shared agent's row and the background task's Open Chat.
            "session_id": outcome.sessionId.uuidString,
            "needs_input": outcome.needsInput,
            "delegated": true,
            "remote": true,
            "iterations": outcome.assistantTurns,
            "elapsed_seconds": outcome.elapsed,
            "handoff": false,
            "residency_mode": ResidencyPlan.none.mode,
        ]
        if let workspaceName = resolvedWorkspaceName {
            payload["workspace"] = workspaceName
        }
        var usage: [String: Any] = [:]
        if let completionTokens = outcome.completionTokens {
            usage["completion_tokens"] = completionTokens
        }
        if let tps = outcome.tokensPerSecond {
            usage["tokens_per_second"] = (tps * 10).rounded() / 10
        }
        if !usage.isEmpty {
            payload["usage"] = usage
        }
        let digestTokens = TokenEstimator.estimate(capped)
        payload["context"] = [
            "worker_tokens_estimated": outcome.transcriptTokenEstimate,
            "digest_tokens": digestTokens,
            "context_saved_tokens": max(0, outcome.transcriptTokenEstimate - digestTokens),
        ]
        return SubagentResult(payload: payload, summary: capped)
    }

    /// Honest exit mapping for a `.cancelled` runner exit: the cancel
    /// causes get DISTINCT copy (a user stop is not a "time budget" failure).
    /// Pure — unit-testable without a live runner.
    static func cancelError(
        cause: SubagentCancelCause?,
        label: String,
        maxElapsedSeconds: Int
    ) -> SubagentError {
        switch cause {
        case .userInterrupt:
            return .userDenied("Subagent '\(label)' was stopped by the user.", reason: .userStopped)
        case .parentTask:
            return .executionFailed(
                message: "Subagent '\(label)' was cancelled with the parent run.",
                retryable: false,
                reason: .parentCancelled
            )
        case .upstream:
            return .executionFailed(
                message: "Subagent '\(label)' was cancelled by its model or provider.",
                retryable: false,
                reason: .upstreamCancelled
            )
        case .deadline, .none:
            return .timedOut(
                "Subagent '\(label)' hit its \(maxElapsedSeconds)s time budget."
            )
        }
    }

    /// Tool names never exposed inside a spawned child, on top of the target
    /// agent's own policy. Only STRUCTURAL exclusions remain — a worker is
    /// otherwise as capable as the agent it runs as (its own tools, approval
    /// cards, folder, knowledge, skills):
    /// - the spawn family (the retired `spawn_agent`): a bounded child must not fan out
    ///   further — the recursion guard would refuse at runtime, but keeping
    ///   the name out of the schema saves the wasted turns.
    /// - `clarify`: it asks the USER a question, and a spawned child has no
    ///   user surface — the question would strand the run until its deadline.
    ///   Workers signal a blocking question with the `NEEDS INPUT:` contract
    ///   instead (`AgentDelegationDispatcher.delegatedPrompt`).
    static func isExcludedChildTool(_ name: String) -> Bool {
        if SubagentCapabilityRegistry.spawn.toolNames.contains(name) { return true }
        // `prompt_working_folder` is excluded for the same reason: it opens a
        // picker on the LAUNCHING chat's window and re-roots that chat, which
        // a bounded worker must never do on its own. `add_skill` asks the
        // person to add a skill, which only the launching chat may do.
        return name == "clarify" || name == PromptWorkingFolderTool.toolName || name == SkillAddTool.toolName
    }

    /// The target agent's cancellation-safe enabled tools, as the child's
    /// schema — the same effective surface the agent sees in its own direct
    /// chat, nothing broader. A non-nil `effectiveEnabledToolNames` is the
    /// user's allowlist; `nil` means "no scope, use the auto surface"
    /// (the documented fallback), which used to collapse to an EMPTY child
    /// allowlist via `?? []` and left every auto-mode helper tool-less.
    /// The allowlist path additionally unions the capability-gated names
    /// (web search, charts, DB, …) — mirroring the direct-chat resolver,
    /// where those toggles always apply ON TOP of the allowlist (an agent
    /// whose seeded `manualToolNames` predates a capability keeps that
    /// capability in chat, so its child must keep it too). Either path then
    /// applies the child exclusions and intersects with tools that expose
    /// audited abort-and-drain ownership. A direct-chat tool without that
    /// ownership is deliberately absent rather than becoming an
    /// uninterruptible spawned operation.
    @MainActor
    static func agentChildToolSpecs(agentId: UUID) -> [Tool] {
        let caps = AgentManager.shared.effectiveCapabilities(for: agentId)
        guard caps.toolsEnabled else { return [] }
        let names: [String]
        if let manual = AgentManager.shared.effectiveEnabledToolNames(for: agentId) {
            names = childToolNames(manual: manual, capabilities: caps)
        } else {
            names = autoChildToolNames(capabilities: caps)
        }
        guard !names.isEmpty else { return [] }
        return ToolRegistry.shared.specsForSpawnedOperations(
            forTools: names.filter {
                ToolRegistry.shared.isDynamicToolGranted($0, agentId: agentId)
            }
        )
    }

    /// The tool NAMES an auto-surface (nil-allowlist) agent's child may
    /// carry: the same capability-gated baseline `resolveTools` grants that
    /// agent in direct chat, at name level. Allowlist agents union this set
    /// on top of their list (`childToolNames`), because direct chat applies
    /// the capability toggles unconditionally too. Folder/sandbox workspace
    /// tools are deliberately absent: direct chat exposes them only when a
    /// folder or sandbox execution mode is active, which a bounded child does
    /// not have. Pure, so it is unit-testable without the registry; the
    /// spawn-safety intersection (`specsForSpawnedOperations`) remains the
    /// final gate.
    static func autoChildToolNames(capabilities caps: AgentCapabilities) -> [String] {
        // Worker baseline comes from the declarative surface policy
        // (`ToolRegistry.spawnedWorkerBaselineToolNames`): time for
        // grounding plus `share_artifact`, the worker's only path for
        // delivering generated files to the user.
        var names: Set<String> = ToolRegistry.spawnedWorkerBaselineToolNames
        if !caps.calculatorEnabled { names.remove(CalculatorTool.toolName) }
        if !caps.artifactsEnabled { names.remove("share_artifact") }
        if caps.webSearchEnabled {
            names.formUnion(["web_search", "search_and_extract"])
        }
        if caps.dbEnabled { names.formUnion(SystemPromptComposer.agentDBToolNames) }
        if caps.renderChartEnabled { names.insert("render_chart") }
        if caps.speakEnabled { names.insert("speak") }
        if caps.searchMemoryEnabled { names.insert("search_memory") }
        if caps.selfSchedulingEnabled {
            names.formUnion(SystemPromptComposer.schedulerToolNames)
        }
        if caps.knowledgeEnabled {
            names.formUnion(SystemPromptComposer.knowledgeToolNames)
            if caps.knowledgeCuratorEnabled {
                names.formUnion(SystemPromptComposer.knowledgeCuratorToolNames)
            }
        }
        // Apple app families are a capability toggle like the others: a
        // spawned Mail agent must carry `mail_*` exactly as it does in direct
        // chat (the execution gate re-checks the owning app per call).
        names.formUnion(AppleApp.toolNames(for: caps.enabledAppleApps))
        return names.filter { !isExcludedChildTool($0) }.sorted()
    }

    /// The tool NAMES a spawned child carries: the target agent's allowlist
    /// plus the full capability-gated surface (`autoChildToolNames`) it has
    /// enabled. Capability tools (web search, knowledge, DB, charts, speak,
    /// memory recall, scheduler) are controlled by their toggles — not the
    /// tools list — so a seeded/manual `manualToolNames` rarely contains
    /// them; folding them here mirrors the chat resolver (which unions the
    /// toggles on top of the allowlist unconditionally), otherwise a spawned
    /// web-search or knowledge agent is silently missing the very tools its
    /// toggles grant in direct chat. The grant boundary is unchanged —
    /// knowledge collections resolve per-agent via `currentAgentId` at
    /// execution, so the child sees only its OWN granted collections (and is
    /// denied when it has none). Pure, so it is unit-testable without the
    /// registry. Spawn-capability tools and `clarify` are dropped for children.
    static func childToolNames(
        manual: [String],
        capabilities caps: AgentCapabilities
    ) -> [String] {
        var names = Set(manual)
        names.formUnion(autoChildToolNames(capabilities: caps))
        return Array(names.filter { !isExcludedChildTool($0) })
    }

    /// Identity used only while a spawned child's tool body crosses the shared
    /// `ToolRegistry` boundary. A configured-agent spawn must execute with the
    /// selected target agent's UUID so its tool policy, secrets, database, and
    /// sandbox scope match the persona whose prompt/schema the model received;
    /// with no target persona the launcher's UUID is kept. The surrounding
    /// inference/admission/handoff lifecycle remains launcher-owned; this
    /// value is bound around each tool operation, not around
    /// `AgentSubagentRunner.run`.
    static func childToolExecutionAgentId(
        targetAgentId: UUID?,
        launcherAgentId: UUID
    ) -> UUID {
        targetAgentId ?? launcherAgentId
    }

    /// Build the child's toolset: the target agent's cancellation-audited
    /// tools (`agentSpecs`); `nil` keeps the run text-only. The closure
    /// enforces the allowlist, dispatches through the shared `ToolRegistry`
    /// (its permission gate + schema preflight included), and narrates each
    /// call to the live feed. There is no per-run tool-call cap: the turn and
    /// wall-clock budgets bound the run.
    ///
    /// `specs` / `dispatch` are injection seams for unit tests (production
    /// passes nil → the target agent's live specs + registry dispatch).
    ///
    /// `parentSessionId` enables the worker `share_artifact` intercept: the
    /// raw marker result is processed at worker time (file copied into the
    /// parent session's artifact store), the typed artifact is deposited in
    /// `SpawnArtifactCollector`, and the worker model receives only a
    /// compact confirmation — the marker blob never enters the child
    /// transcript or digest. `artifactCounter` (when supplied) counts the
    /// deposits so `run` can report `artifacts_shared` in the payload.
    static func makeToolset(
        feed: SubagentFeed?,
        agentSpecs: [Tool] = [],
        specs specsOverride: [Tool]? = nil,
        executionAgentId: UUID? = nil,
        dispatch: (@Sendable (ServiceToolInvocation) async -> String)? = nil,
        parentSessionId: String? = nil,
        artifactCounter: ToolCallCounter? = nil
    ) async -> AgentSubagentToolset? {
        // Agent tools first (the persona's own contract), test-seam extras
        // after; first spec wins on a name collision.
        var specs: [Tool] = []
        var seen = Set<String>()
        for spec in agentSpecs + (specsOverride ?? [])
        where seen.insert(spec.function.name).inserted {
            specs.append(spec)
        }
        guard !specs.isEmpty else { return nil }
        let allowed = Set(specs.map { $0.function.name })
        // The parent chat publishes its own request scope. A spawned
        // agent executes inside that task, so leaving the TaskLocal inherited
        // makes the registry reject the child's legitimately exposed tools as
        // "not available in this conversation". Publish a distinct scope from
        // the child's exact schema for the lifetime of every child dispatch.
        // Keep one scope for the whole run so capabilities_load can grow it
        // additively, just like the direct chat loop.
        let childExecutionScope = ToolExecutionScope(exposed: specs)
        let counter = ToolCallCounter()
        let dispatchCall: @Sendable (ServiceToolInvocation) async -> String =
            dispatch
            ?? { invocation in
                do {
                    return try await ToolRegistry.shared.execute(
                        name: invocation.toolName,
                        argumentsJSON: invocation.jsonArguments,
                        ownsExecutionUntilTermination: true
                    )
                } catch {
                    return ToolEnvelope.fromError(error, tool: invocation.toolName)
                }
            }
        return AgentSubagentToolset(
            specs: specs,
            beginExecution: { [weak feed] invocation in
                guard allowed.contains(invocation.toolName) else {
                    return OwnedSubagentOperation {
                        ToolEnvelope.failure(
                            kind: .rejected,
                            message:
                                "Tool '\(invocation.toolName)' is not available inside this subagent. "
                                + "Available: \(allowed.sorted().joined(separator: ", ")).",
                            tool: invocation.toolName,
                            retryable: false
                        )
                    }
                }
                let used = counter.increment()
                feed?.emit(
                    SubagentActivityEvent(
                        step: used,
                        kind: .act,
                        title: invocation.toolName,
                        detail: Self.toolCallDetail(invocation)
                    )
                )
                return OwnedSubagentOperation {
                    let executeInChildScope: @Sendable () async -> String = {
                        await ChatExecutionContext.$toolExecutionScope.withValue(
                            childExecutionScope
                        ) {
                            await dispatchCall(invocation)
                        }
                    }
                    let raw: String
                    if let executionAgentId {
                        raw = await ChatExecutionContext.$currentAgentId.withValue(
                            executionAgentId
                        ) {
                            await executeInChildScope()
                        }
                    } else {
                        raw = await executeInChildScope()
                    }
                    // Worker artifact delivery: process the marker blob NOW
                    // (into the parent session's artifact store), deposit
                    // the typed artifact for the parent to drain, and hand
                    // the worker model a compact confirmation only.
                    guard invocation.toolName == "share_artifact",
                        let parentSessionId
                    else { return raw }
                    let outcome = SpawnArtifactCollector.processWorkerShareArtifact(
                        rawResult: raw,
                        parentSessionId: parentSessionId
                    )
                    if outcome.sharedFilename != nil {
                        _ = artifactCounter?.increment()
                    }
                    return outcome.modelResult
                }
            }
        )
    }

    /// Compact one-line feed detail for a child tool call: the `path` /
    /// `query` argument when present, else nothing (never the raw JSON).
    private static func toolCallDetail(_ invocation: ServiceToolInvocation) -> String? {
        guard let data = invocation.jsonArguments.data(using: .utf8),
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let value = (obj["path"] ?? obj["query"] ?? obj["pattern"]) as? String
        guard let value, !value.isEmpty else { return nil }
        return value.count > 80 ? String(value.prefix(80)) + "…" : value
    }

    /// Shared "not spawnable" denial copy for local and workspace targets, so
    /// the messages can't drift. `kind` is the capitalized noun ("Agent" /
    /// "Workspace agent"); the tab pointer differs for the Orchestrator vs a
    /// custom agent.
    private static func notSpawnableMessage(
        kind: String,
        name: String,
        isDefault: Bool
    ) -> String {
        isDefault
            ? "\(kind) '\(name)' is not spawnable. Add it in Settings → Agents → Delegation → Allowed subagents."
            : "\(kind) '\(name)' is not spawnable from this agent. Add it in the agent's Abilities → Subagents → Allowed subagents."
    }

    private func seedMessages(
        systemPrompt: String,
        input: String,
        memorySection: String? = nil
    ) -> [ChatMessage] {
        var msgs: [ChatMessage] = []
        let sys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sys.isEmpty { msgs.append(ChatMessage(role: "system", content: sys)) }
        msgs.append(
            ChatMessage(
                role: "user",
                content: Self.seedUserContent(input: input, memorySection: memorySection)
            )
        )
        return msgs
    }

    /// Child seed system prompt: the target agent's persona plus its
    /// `## Knowledge` grant manifest and database section, joined the way
    /// the direct-chat composer stacks sections. Pure, for unit tests.
    static func childSystemPrompt(
        persona: String,
        knowledgeSection: String?,
        databaseSection: String? = nil
    ) -> String {
        [persona, knowledgeSection, databaseSection]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    static let childDatabaseUnavailableLine =
        "Your database is not available in this run. Do not look for it under "
        + "other tool names or through the shell."

    /// The child's database section: the live schema snapshot when `db_*`
    /// tools are in its schema, one "not available" line when the agent has
    /// Database on but none survived, otherwise nothing. Pure apart from the
    /// injected snapshot read, for unit tests.
    static func childDatabaseSection(
        dbEnabled: Bool,
        childToolNames: Set<String>,
        schemaSnapshot: () -> String
    ) -> String? {
        guard dbEnabled else { return nil }
        guard !childToolNames.isDisjoint(with: SystemPromptComposer.agentDBToolNames) else {
            return childDatabaseUnavailableLine
        }
        let snapshot = schemaSnapshot()
        return snapshot.isEmpty ? nil : snapshot
    }

    /// Child seed user content: the target agent's `[Memory]` recall rides
    /// as a prefix of the spawn input — byte-identical shape to direct
    /// chat's `injectMemoryPrefix`, so the agent's recall contract holds in
    /// both surfaces. Pure, for unit tests.
    static func seedUserContent(input: String, memorySection: String?) -> String {
        guard
            let trimmed = memorySection?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return input }
        return "[Memory]\n\(trimmed)\n[/Memory]\n\n\(input)"
    }
}

/// Thread-safe per-run tool-call counter for the child toolset closure
/// (parallel waves may execute two child calls concurrently). Also used
/// as the per-run shared-artifact counter (`makeToolset(artifactCounter:)`).
final class ToolCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Increment and return the new total.
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    /// Current total without incrementing.
    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
