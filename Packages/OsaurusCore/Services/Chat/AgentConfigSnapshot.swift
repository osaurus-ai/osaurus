//
//  AgentConfigSnapshot.swift
//  osaurus
//
//  One-shot capture of every `AgentManager.shared.effective*` field that
//  the prompt composer reads while assembling a chat context. Captured on
//  the MainActor at the start of compose and threaded down through helpers
//  so the rest of the pipeline never re-queries `AgentManager.shared`.
//
//  Why a snapshot: each `effective*` accessor is a MainActor hop that
//  reads `AgentManager` plus (in some cases) `ChatConfigurationStore` /
//  `MemoryConfigurationStore`. The composer used to make 6–7 of them per
//  compose, and a sibling MainActor task (test setup, plugin install,
//  skill toggle) could mutate state mid-fan-out. The race window comment
//  on `PluginCreatorGate.Inputs` exists because of this. Capturing once
//  closes the window structurally — every gate sees the same view of
//  the world.
//

import Foundation

/// Effective spawn settings frozen with the rest of one chat turn.
///
/// The Default agent reads these values from `SubagentConfiguration`; custom
/// agents read their own `AgentSettings`. Capturing the resolved values here
/// keeps prompt guidance and JSON schemas on one immutable view even when the
/// settings editor saves while context composition is suspended.
public struct AgentSpawnConfigSnapshot: Sendable, Equatable {
    let agentIDs: [UUID]
    let budgets: SubagentBudgets
    let launcherModelOverride: String?
    /// Allow-listed shared workspace agents (durable refs; presence is
    /// deliberately NOT part of this snapshot so the composed prompt never
    /// changes when a teammate's host goes offline).
    let workspaceAgents: [WorkspaceAgentRef]

    init(
        agentIDs: [UUID],
        budgets: SubagentBudgets,
        launcherModelOverride: String?,
        workspaceAgents: [WorkspaceAgentRef] = []
    ) {
        self.agentIDs = agentIDs
        self.budgets = budgets
        self.launcherModelOverride = launcherModelOverride
        self.workspaceAgents = workspaceAgents
    }
}

public struct AgentConfigSnapshot: Sendable, Equatable {

    /// Agent id this snapshot was captured for. Used by gates that
    /// depend on default-vs-custom routing (e.g. the Phase-C
    /// default-agent allowlist filter / configure-tool strip).
    public let agentId: UUID

    /// OR of the request-scoped `toolsDisabled` flag and the agent's
    /// `effectiveToolsDisabled`. `requestToolsDisabled` is an explicit
    /// request/surface override; no chat-wide persisted setting is folded into
    /// agent-backed requests.
    public let toolsDisabled: Bool

    /// Explicit request/surface tool suppression in isolation, kept separable
    /// from the per-agent Tools toggle. Unlike the per-agent toggle, sandbox
    /// mode does not override it.
    public let globalToolsDisabled: Bool

    /// Mirrors `AgentManager.effectiveMemoryDisabled` (folds in the
    /// global `MemoryConfiguration.enabled` switch).
    public let memoryDisabled: Bool

    /// Resolved autonomous-execution config, or nil when not configured.
    public let autonomousConfig: AutonomousExecConfig?

    /// True when autonomous execution is enabled.
    public var autonomousEnabled: Bool { autonomousConfig?.enabled == true }

    /// True when autonomous execution is enabled AND plugin creation is
    /// permitted on that config — same boolean the plugin-creator gate
    /// consumes.
    public var canCreatePlugins: Bool {
        autonomousConfig.map { $0.enabled && $0.pluginCreate } ?? false
    }

    /// Resolved tool-selection mode (auto vs manual).
    public let toolMode: ToolSelectionMode

    /// Resolved model id used for the request, or nil when no model has
    /// been picked yet.
    public let model: String?

    /// Canonical local-bundle `config.json.model_type` captured alongside the
    /// selected model. This keeps family guidance architecture-derived and
    /// session-deterministic instead of re-reading a changing scan cache.
    public let modelType: String?

    /// User-selected manual tool names, or nil when not in manual mode.
    public let manualToolNames: [String]?

    /// User-customised persona string, or "" when blank. Use
    /// `SystemPromptTemplates.effectivePersona(systemPrompt)` to fold in
    /// the default fallback.
    public let systemPrompt: String

    /// Project this compose runs inside, when the chat belongs to one.
    /// Drives the shared project-memory recall lane; nil (every non-project
    /// chat) leaves the memory pipeline exactly as before.
    public let projectId: UUID?

    /// Whether the Agent DB feature (spec §5.5) is enabled for this agent.
    /// Drives both tool gating (the `db_*` tools are filtered out when
    /// false) and prompt injection (the onboarding block + schema
    /// snapshot are omitted).
    public let dbEnabled: Bool

    /// Per-agent opt-in for the `render_chart` tool. When false the tool
    /// is stripped from the model-visible schema (it stays registered in
    /// `ToolRegistry` for direct execution / ChatView interception).
    public let renderChartEnabled: Bool

    /// Per-agent opt-in for the `speak` (voice output) tool.
    public let speakEnabled: Bool

    /// Per-agent opt-in for the `search_memory` recall tool. Independent
    /// of `memoryDisabled` (which gates injection + recording); this only
    /// controls whether the model can recall memory mid-session.
    public let searchMemoryEnabled: Bool

    /// Per-agent gate for the native `web_search` tool and its dynamic
    /// sibling `search_and_extract`. Default ON (free providers work with
    /// zero config); when false both tools are stripped from the schema.
    public let webSearchEnabled: Bool

    /// Per-agent opt-in for the self-scheduling tools (`schedule_next_run` /
    /// `cancel_next_run` / `notify`). Decoupled from the schedule-mode picker
    /// (which only sets host-enforced bounds); when false those tools are
    /// stripped from the model-visible schema.
    public let selfSchedulingEnabled: Bool

    /// Per-agent opt-in for the Computer Use feature. Unlike the lean-by-
    /// default built-in gates above, this is enforced authoritatively in
    /// `resolveTools` — `computer_use` is stripped in BOTH auto and manual
    /// mode unless the agent has opted in.
    public let computerUseEnabled: Bool
    /// Per-agent opt-in for Browser Use. Enforced authoritatively in
    /// `resolveTools` like `computer_use` — `browser_use` is stripped in BOTH
    /// auto and manual mode unless the custom agent has opted in. The built-in
    /// Default agent is hard-off for Browser Use.
    public let browserUseEnabled: Bool
    /// Per-agent opt-in for `spawn`. Enforced authoritatively in `resolveTools`
    /// — stripped unless the agent has opted in AND has at least one spawnable
    /// agent or model. There is no global master gate; the Default agent is
    /// governed by its own global pool instead.
    public let spawnDelegationEnabled: Bool
    /// Per-agent opt-in for `image`. Enforced in `resolveTools` — stripped
    /// unless the agent opted in (custom agents) / the global image switch is on
    /// (Default agent).
    public let imageEnabled: Bool
    /// Per-agent opt-in for billable remote `video`.
    public let videoEnabled: Bool
    /// Stable IDs of agents this agent may delegate to. Drives the "is there
    /// anything to delegate to?" half of the delegation visibility gate for
    /// custom agents.
    public let spawnableAgentIDs: [UUID]
    /// Transitional legacy payload. It must be resolved uniquely against the
    /// live descriptor catalog before use and is never itself an auth key.
    let legacySpawnableAgentNames: [String]
    /// Shared workspace agents this agent may delegate to
    /// (per-agent allow-list; the Default agent uses the global pool).
    public let spawnableWorkspaceAgents: [WorkspaceAgentRef]
    /// Effective Default-vs-custom spawn settings captured with this turn. Nil
    /// exists only for source-compatible hand-built test snapshots;
    /// production `capture(...)` always supplies it.
    let spawnConfiguration: AgentSpawnConfigSnapshot?
    /// Per-agent opt-in for the knowledge tools, pre-folded with "has at
    /// least one granted collection" — false strips `search_knowledge` /
    /// `read_knowledge` / `list_knowledge` from the model-visible schema.
    /// Execution-time scoping happens in the tools themselves.
    public let knowledgeEnabled: Bool
    /// DEPRECATED and inert. Gated `propose_knowledge_update`, removed with
    /// the proposal architecture. Kept so existing agent JSON still decodes;
    /// nothing reads it, and writing follows the collection grant instead.
    public let knowledgeCuratorEnabled: Bool
    /// Granted collections resolved to enabled ones at capture time
    /// (name + summary only). Feeds the `## Knowledge` prompt section —
    /// `knowledgeEnabled` alone only gates the tools into the schema; this
    /// is what tells the model WHAT the granted corpora contain.
    public let knowledgeCollections: [KnowledgeGrantDescriptor]

    /// True when this agent owns at least one proactive channel destination
    /// that is usable from the current run source. Gates the narrow
    /// `agent_channel_publish` tool into the schema; the broad
    /// `agent_channel_*` catalog stays deferred behind capability loading.
    public let hasChannelPublishDestinations: Bool

    /// Built-in Apple app families enabled for this agent. Enforced
    /// authoritatively in `resolveTools`: every `AppleApp.toolNames` entry for
    /// an app NOT in this set is stripped in both auto and manual mode, and
    /// the Default agent never receives any Apple tool (its allowlist wins).
    public let enabledAppleApps: Set<AppleApp>

    /// `workflow_<slug>` tools of the installed workflows this custom agent
    /// has enabled (Agents → Workflows). Empty for the Orchestrator, which
    /// reaches workflows through `run_workflow`, and for the Architect.
    public let workflowToolNames: [String]

    /// Whether any installed workflow is visible to the Orchestrator. The
    /// Orchestrator's `run_workflow` is in its schema only when this is true.
    public let hasOrchestratorWorkflows: Bool
    /// What `run_workflow` can run, captured with `hasOrchestratorWorkflows`
    /// for the Orchestrator's Team section. Empty for every other agent.
    public let orchestratorTeam: OrchestratorTeam
    /// Per-agent opt-ins for the specialist built-ins (`calculate`, and the
    /// host-folder redaction pair `detect_pii` / `redact_file`).
    public let calculatorEnabled: Bool
    public let redactionToolsEnabled: Bool
    /// Per-agent gates for the agent-loop built-ins: `todo` + `complete`,
    /// `clarify`, and `share_artifact`. Default on.
    public let taskChecklistEnabled: Bool
    public let clarifyEnabled: Bool
    public let artifactsEnabled: Bool
    /// The agent's Skills ability (`Agent.skillsOn`). Default off.
    public let skillsEnabled: Bool
    /// The agent's working folder is read only (`AgentSettings.workingFolderReadOnly`).
    public let workingFolderReadOnly: Bool
    /// The agent's Code Mode (`AgentManager.effectiveCodeMode`): its chats
    /// start on the coding surface in a folder of any kind and in the
    /// sandbox.
    public let codeModeEnabled: Bool
    /// The Orchestrator's mode (`DefaultAgentConfiguration.orchestratorMode`);
    /// `.router` for every other agent.
    public let orchestratorMode: OrchestratorMode

    /// The Orchestrator in router mode: the routing surface, the addendum
    /// prompt, and the Orchestrator context policy.
    public var isRouterOrchestrator: Bool {
        agentId == Agent.defaultId && orchestratorMode == .router
    }

    /// The Orchestrator in agent mode: it works like a custom agent and also
    /// holds the configure tools.
    public var isOrchestratorAgent: Bool {
        agentId == Agent.defaultId && orchestratorMode == .agent
    }

    public init(
        agentId: UUID,
        toolsDisabled: Bool,
        globalToolsDisabled: Bool = false,
        memoryDisabled: Bool,
        autonomousConfig: AutonomousExecConfig?,
        toolMode: ToolSelectionMode,
        model: String?,
        modelType: String? = nil,
        manualToolNames: [String]?,
        systemPrompt: String,
        dbEnabled: Bool,
        renderChartEnabled: Bool = false,
        speakEnabled: Bool = false,
        searchMemoryEnabled: Bool = false,
        webSearchEnabled: Bool = true,
        selfSchedulingEnabled: Bool = false,
        computerUseEnabled: Bool = false,
        browserUseEnabled: Bool = false,
        spawnDelegationEnabled: Bool = false,
        imageEnabled: Bool = false,
        videoEnabled: Bool = false,
        spawnableAgentIDs: [UUID] = [],
        spawnableAgentNames: [String] = [],
        spawnableWorkspaceAgents: [WorkspaceAgentRef] = [],
        spawnConfiguration: AgentSpawnConfigSnapshot? = nil,
        knowledgeEnabled: Bool = false,
        knowledgeCuratorEnabled: Bool = false,
        knowledgeCollections: [KnowledgeGrantDescriptor] = [],
        hasChannelPublishDestinations: Bool = false,
        projectId: UUID? = nil,
        enabledAppleApps: Set<AppleApp> = [],
        workflowToolNames: [String] = [],
        hasOrchestratorWorkflows: Bool = false,
        orchestratorTeam: OrchestratorTeam = OrchestratorTeam(),
        calculatorEnabled: Bool = false,
        redactionToolsEnabled: Bool = false,
        taskChecklistEnabled: Bool = true,
        clarifyEnabled: Bool = true,
        artifactsEnabled: Bool = true,
        skillsEnabled: Bool = false,
        workingFolderReadOnly: Bool = false,
        codeModeEnabled: Bool = false,
        orchestratorMode: OrchestratorMode = .router
    ) {
        self.codeModeEnabled = codeModeEnabled
        self.orchestratorMode = agentId == Agent.defaultId ? orchestratorMode : .router
        self.agentId = agentId
        self.projectId = projectId
        self.toolsDisabled = toolsDisabled
        self.globalToolsDisabled = globalToolsDisabled
        self.memoryDisabled = memoryDisabled
        self.autonomousConfig = autonomousConfig
        self.toolMode = toolMode
        self.model = model
        self.modelType = modelType
        self.manualToolNames = manualToolNames
        self.systemPrompt = systemPrompt
        self.dbEnabled = dbEnabled
        self.renderChartEnabled = renderChartEnabled
        self.speakEnabled = speakEnabled
        self.searchMemoryEnabled = searchMemoryEnabled
        self.webSearchEnabled = webSearchEnabled
        self.selfSchedulingEnabled = selfSchedulingEnabled
        self.computerUseEnabled = computerUseEnabled
        self.browserUseEnabled = browserUseEnabled
        self.spawnDelegationEnabled = spawnDelegationEnabled
        self.imageEnabled = imageEnabled
        self.videoEnabled = videoEnabled
        self.spawnableAgentIDs = SpawnableAgentIdentity.normalizedIDs(spawnableAgentIDs)
        self.legacySpawnableAgentNames = spawnableAgentNames
        self.spawnableWorkspaceAgents = spawnableWorkspaceAgents
        self.spawnConfiguration = spawnConfiguration
        self.knowledgeEnabled = knowledgeEnabled
        self.knowledgeCuratorEnabled = knowledgeCuratorEnabled
        self.knowledgeCollections = knowledgeCollections
        self.hasChannelPublishDestinations = hasChannelPublishDestinations
        self.enabledAppleApps = enabledAppleApps
        self.workflowToolNames = workflowToolNames
        self.hasOrchestratorWorkflows = hasOrchestratorWorkflows
        self.orchestratorTeam = orchestratorTeam
        self.calculatorEnabled = calculatorEnabled
        self.redactionToolsEnabled = redactionToolsEnabled
        self.taskChecklistEnabled = taskChecklistEnabled
        self.clarifyEnabled = clarifyEnabled
        self.artifactsEnabled = artifactsEnabled
        self.skillsEnabled = skillsEnabled
        self.workingFolderReadOnly = workingFolderReadOnly
    }

    /// Read every `effective*` field in one MainActor batch.
    ///
    /// `requestToolsDisabled` is an explicit per-request override. Native chat
    /// and `/agents/{id}/run` leave it false and use the target agent's
    /// dedicated capability state.
    /// `modelOverride` lets the caller pin a specific model id (e.g. an
    /// HTTP request that named a model the agent doesn't default to);
    /// when nil, the agent's effective model is used.
    @MainActor
    public static func capture(
        agentId: UUID,
        requestToolsDisabled: Bool = false,
        modelOverride: String? = nil,
        modelTypeOverride: String? = nil,
        projectId: UUID? = nil
    ) -> AgentConfigSnapshot {
        // Project knowledge collections join the agent's grants for this
        // compose: they gate the knowledge tools into the schema even when
        // the agent's own knowledge opt-in is off, matching the union the
        // tools apply at execution time (`KnowledgeToolScope.resolve`).
        let projectCollections: [KnowledgeCollection] = {
            guard let projectId,
                let project = ProjectManager.shared.project(for: projectId)
            else { return [] }
            return KnowledgeManager.shared.enabledCollections(
                withIds: project.knowledgeCollectionIds)
        }()
        let mgr = AgentManager.shared
        // One resolve services every capability gate (positive polarity),
        // closing the mid-fan-out race the old per-field calls risked.
        let caps = mgr.effectiveCapabilities(for: agentId)
        let subagentConfig = SubagentConfigurationStore.snapshot()
        let isDefault = agentId == Agent.defaultId
        let settings = mgr.agent(for: agentId)?.settings
        let orchestratorTeam = isDefault ? RoutableWorkflowCatalog.team() : OrchestratorTeam()
        let sharedParallelLimit =
            SpawnBatchConcurrencyContract.configuredLimit(
                for: ServerRuntimeSettingsStore.snapshot()
            )
        let spawnConfiguration = AgentSpawnConfigSnapshot(
            agentIDs: SubagentToolVisibility.effectiveSpawnableAgents(
                isDefault: isDefault,
                config: subagentConfig,
                perAgentEnabled: caps.spawnDelegationEnabled,
                perAgentTargets: caps.spawnableAgentIDs
            ).filter { $0 != agentId },
            budgets: SubagentToolVisibility.effectiveBudgets(
                isDefault: isDefault,
                config: subagentConfig,
                settings: settings,
                sharedParallelLimit: sharedParallelLimit
            ),
            launcherModelOverride: SubagentToolVisibility.effectiveSubagentModel(
                capabilityId: SubagentCapabilityRegistry.spawn.id,
                isDefault: isDefault,
                config: subagentConfig,
                settings: settings
            ),
            workspaceAgents: SubagentToolVisibility.effectiveSpawnableWorkspaceAgents(
                isDefault: isDefault,
                config: subagentConfig,
                perAgentEnabled: caps.spawnDelegationEnabled,
                perAgentTargets: caps.spawnableWorkspaceAgents
            )
        )
        return AgentConfigSnapshot(
            agentId: agentId,
            toolsDisabled: requestToolsDisabled || !caps.toolsEnabled,
            globalToolsDisabled: requestToolsDisabled,
            memoryDisabled: !caps.memoryEnabled,
            autonomousConfig: mgr.effectiveAutonomousExec(for: agentId),
            toolMode: mgr.effectiveToolSelectionMode(for: agentId),
            model: modelOverride ?? mgr.effectiveModel(for: agentId),
            modelType: modelTypeOverride,
            manualToolNames: mgr.effectiveManualToolNames(for: agentId),
            systemPrompt: mgr.effectiveSystemPrompt(for: agentId),
            dbEnabled: caps.dbEnabled,
            renderChartEnabled: caps.renderChartEnabled,
            speakEnabled: caps.speakEnabled,
            searchMemoryEnabled: caps.searchMemoryEnabled,
            webSearchEnabled: caps.webSearchEnabled,
            selfSchedulingEnabled: caps.selfSchedulingEnabled,
            computerUseEnabled: caps.computerUseEnabled,
            browserUseEnabled: caps.browserUseEnabled,
            spawnDelegationEnabled: caps.spawnDelegationEnabled,
            imageEnabled: caps.imageEnabled,
            videoEnabled: caps.videoEnabled,
            spawnableAgentIDs: caps.spawnableAgentIDs,
            spawnableAgentNames: caps.legacySpawnableAgentNames,
            spawnableWorkspaceAgents: caps.spawnableWorkspaceAgents,
            spawnConfiguration: spawnConfiguration,
            // Pre-fold the "anything to search?" half of the gate, like the
            // spawn tools: enabled with zero grants keeps the tools hidden.
            // Project collections open the gate on their own.
            knowledgeEnabled: (caps.knowledgeEnabled && !caps.knowledgeCollectionIds.isEmpty)
                || !projectCollections.isEmpty,
            knowledgeCuratorEnabled: caps.knowledgeCuratorEnabled
                && !caps.knowledgeCollectionIds.isEmpty,
            // Same grant resolution the tools use at execution time
            // (`effectiveKnowledgeCollections` ∪ project collections),
            // captured here so the prompt section can't race a
            // mid-compose grant edit.
            knowledgeCollections: {
                var collections = mgr.effectiveKnowledgeCollections(for: agentId)
                let known = Set(collections.map(\.id))
                collections += projectCollections.filter { !known.contains($0.id) }
                return collections.map(\.grantDescriptor)
            }(),
            // Source-usable = enabled, outbound mode != off, and explicitly
            // allowed from this run provenance. Keep the tool out when no
            // matching Where It Can Post section can be rendered; otherwise
            // the model has no valid binding_id and may mistake a capability id
            // (for example plugin/osaurus.calendar) for a channel binding.
            hasChannelPublishDestinations: !AgentChannelAutoDestinationResolver
                .effectiveConfiguration()
                .usableBindings(
                    agentId: agentId,
                    source: ChatExecutionContext.currentSessionSource
                )
                .isEmpty,
            projectId: projectId,
            enabledAppleApps: caps.enabledAppleApps,
            workflowToolNames: isDefault || agentId == Agent.architectId
                ? [] : WorkflowTool.toolNames(enabled: settings?.enabledWorkflowIDs ?? []),
            hasOrchestratorWorkflows: !orchestratorTeam.isEmpty,
            orchestratorTeam: orchestratorTeam,
            calculatorEnabled: caps.calculatorEnabled,
            redactionToolsEnabled: caps.redactionToolsEnabled,
            taskChecklistEnabled: caps.taskChecklistEnabled,
            clarifyEnabled: caps.clarifyEnabled,
            artifactsEnabled: caps.artifactsEnabled,
            skillsEnabled: caps.skillsEnabled,
            workingFolderReadOnly: !isDefault && settings?.workingFolderReadOnly == true,
            codeModeEnabled: mgr.effectiveCodeMode(for: agentId),
            orchestratorMode: mgr.effectiveOrchestratorMode(for: agentId)
        )
    }
}
