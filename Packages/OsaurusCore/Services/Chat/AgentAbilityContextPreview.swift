//
//  AgentAbilityContextPreview.swift
//  osaurus
//
//  Prices an agent's DRAFT capability state for the Abilities overview:
//  the editor's local toggle values are folded into an `AgentConfigSnapshot`
//  (before the debounced save lands) and run through the exact same
//  `composePreviewContext` pipeline the chat Context Budget popover uses,
//  so the overview can never disagree with the next real send's gates.
//
//  The headline number is "estimated startup context" — the static system
//  prompt + resolved tool schema a fresh chat would ship — NOT the model's
//  context window and NOT a tokenizer-accurate count (everything rides on
//  the shared chars/4 heuristic in `TokenEstimator`). Memory is a per-turn,
//  query-dependent injection, so it is surfaced as an upper bound
//  (`memoryUpperTokens`, the user's configured memory budget) that widens
//  the estimate into a range instead of pretending to a single number.
//

import Foundation

/// Result of pricing a draft capability state. Equatable so views can use
/// it as an animation/`task(id:)` anchor.
struct AgentAbilityContextPreview: Equatable {

    /// The editor's local values across every Abilities tab. Optional
    /// specialist-tab fields inherit the persisted snapshot when a caller
    /// does not own a live draft for them (for example, older tests).
    struct Draft: Equatable {
        var toolsEnabled: Bool
        var memoryEnabled: Bool
        var dbEnabled: Bool
        var renderChartEnabled: Bool
        var speakEnabled: Bool
        var searchMemoryEnabled: Bool
        var webSearchEnabled: Bool
        var selfSchedulingEnabled: Bool
        /// Knowledge retrieval tools plus the grant manifest section.
        var knowledgeEnabled: Bool
        /// Curator role — prices the proposal/ticket tools. Folded with
        /// `knowledgeEnabled` at compute time like the real send path.
        var knowledgeCuratorEnabled: Bool
        /// Autonomous (sandbox) execution — the Code Execution master switch.
        var codeExecutionEnabled: Bool
        /// The editor's local model selection (nil = inherit global default).
        var model: String?
        /// Live Tools-tab state. The assigned-name set remains part of the
        /// snapshot in both modes; manual mode exposes it eagerly, while auto
        /// mode uses it as the on-demand capability pool.
        var toolMode: ToolSelectionMode? = nil
        var manualToolNames: [String]? = nil
        /// Live Subagents-tab gates and spawn configuration.
        var computerUseEnabled: Bool? = nil
        var browserUseEnabled: Bool? = nil
        var spawnDelegationEnabled: Bool? = nil
        var imageEnabled: Bool? = nil
        var videoEnabled: Bool? = nil
        var spawnableAgentIDs: [UUID]? = nil
        var spawnConfiguration: AgentSpawnConfigSnapshot? = nil
        /// Live Abilities-tab Apple Apps toggles (nil = use the stored set).
        var enabledAppleApps: Set<AppleApp>? = nil
        /// Live optional built-in tool toggles (nil = use the stored value).
        var calculatorEnabled: Bool? = nil
        var redactionToolsEnabled: Bool? = nil
        var taskChecklistEnabled: Bool? = nil
        var clarifyEnabled: Bool? = nil
        var artifactsEnabled: Bool? = nil
        var skillsEnabled: Bool? = nil
        /// Live Code Mode toggle (nil = use the stored value).
        var codeModeEnabled: Bool? = nil
        /// Full live Sandbox-tab configuration. `codeExecutionEnabled`
        /// remains the compatibility fallback for Overview-only callers.
        var autonomousConfig: AutonomousExecConfig? = nil
        /// Live collection grants, already resolved to prompt descriptors.
        var knowledgeCollections: [KnowledgeGrantDescriptor]? = nil
        /// `workflow_<slug>` tools of the workflows this agent has turned on
        /// (nil = use the stored set).
        var workflowToolNames: [String]? = nil
        /// Invalidates a SwiftUI `.task(id:)` when tool/plugin registries
        /// change without altering the agent's stored settings.
        var registryRevision: Int = 0
    }

    /// Full per-section breakdown (same shape the chat popover renders).
    let breakdown: ContextBreakdown
    /// Static prefix cost: system prompt sections + tool schema tokens.
    let staticTokens: Int
    /// Upper bound for the per-turn memory injection (0 when memory is
    /// effectively off). Query-dependent at runtime, so this is the
    /// configured `memoryBudgetTokens` cap, not a prediction.
    let memoryUpperTokens: Int
    /// The resolved model's nominal context window, when known.
    let contextWindow: Int?
    /// Size-class auto-disable info (tiny/small windows), when it fired.
    let disable: ContextDisableInfo?
    /// Effective selection mode used to compose the tool surface.
    let toolMode: ToolSelectionMode
    /// Schema tokens of the workflow tools in the composed schema (each
    /// enabled `workflow_<slug>`, or the Orchestrator's `run_workflow`).
    /// Already counted inside the breakdown's "tools" entry.
    let workflowToolTokens: Int
    /// Enabled workflows that reached the schema.
    let workflowCount: Int

    /// Plain-language buckets for the Abilities popover. Raw manifest
    /// labels such as "Platform" are not user-facing.
    struct Category: Identifiable, Equatable {
        enum Kind: String, CaseIterable {
            case instructions, abilities, tools, workflows, memory
        }
        let kind: Kind
        let tokens: Int
        var id: String { kind.rawValue }
        /// Memory is a per-message upper bound, not a startup cost.
        var isPerMessage: Bool { kind == .memory }
    }

    /// `breakdown.context` rolled into categories, in display order, with
    /// empty ones dropped. Workflow schemas move out of "tools" and the
    /// Orchestrator's Team section moves out of "abilities" so workflows
    /// read as their own cost. Startup categories sum to `staticTokens`.
    var categories: [Category] {
        let entries = breakdown.context
        func sum(_ ids: Set<String>) -> Int {
            entries.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.tokens }
        }
        let team = sum([Self.orchestratorTeamSectionId])
        let tools = sum(["tools"])
        let workflowTools = min(workflowToolTokens, tools)
        let abilities = entries
            .filter { !Self.nonAbilitySectionIds.contains($0.id) }
            .reduce(0) { $0 + $1.tokens }

        let values: [(Category.Kind, Int)] = [
            (.instructions, sum(["platform", "persona"])),
            (.abilities, abilities),
            (.tools, tools - workflowTools),
            (.workflows, workflowTools + team),
            (.memory, memoryUpperTokens),
        ]
        return values.compactMap { kind, tokens in
            tokens > 0 ? Category(kind: kind, tokens: tokens) : nil
        }
    }

    static let orchestratorTeamSectionId = "orchestratorTeam"
    private static let nonAbilitySectionIds: Set<String> = [
        "platform", "persona", "tools", "memory", orchestratorTeamSectionId,
    ]

    enum Severity: Equatable {
        case normal
        case warning
        case critical
    }

    /// Best-case startup tokens (no memory injected this turn).
    var lowTokens: Int { staticTokens }
    /// Worst-case startup tokens (memory budget fully used).
    var highTokens: Int { staticTokens + memoryUpperTokens }
    /// Whether the estimate is a range rather than a single value.
    var isRange: Bool { memoryUpperTokens > 0 }

    /// Share of the model window the worst-case startup context occupies,
    /// or nil when the window is unknown (cloud models without metadata).
    var windowFraction: Double? {
        guard let contextWindow, contextWindow > 0 else { return nil }
        return min(1.0, Double(highTokens) / Double(contextWindow))
    }

    /// Runtime-safe portion of the nominal model window. The remaining 15%
    /// absorbs tokenizer-estimation error, matching `ContextBudgetManager`.
    var usableContextWindow: Int? {
        guard let contextWindow, contextWindow > 0 else { return nil }
        return Int(Double(contextWindow) * ContextBudgetManager.safetyMargin)
    }

    /// Startup share of the usable window, which is the actionable number:
    /// this is how much room is consumed before conversation and output.
    var usableWindowFraction: Double? {
        guard let usableContextWindow, usableContextWindow > 0 else { return nil }
        return min(1.0, Double(highTokens) / Double(usableContextWindow))
    }

    /// Keep the warning deliberately restrained: yellow means the fixed
    /// startup payload already consumes a quarter of usable context; red is
    /// reserved for a real safety-limit collision or composer auto-disable.
    var severity: Severity {
        if disable?.disabledTools == true || disable?.disabledMemory == true {
            return .critical
        }
        guard let fraction = usableWindowFraction else { return .normal }
        if fraction >= 1 { return .critical }
        if fraction >= 0.25 { return .warning }
        return .normal
    }

    init(
        breakdown: ContextBreakdown,
        staticTokens: Int,
        memoryUpperTokens: Int,
        contextWindow: Int?,
        disable: ContextDisableInfo?,
        toolMode: ToolSelectionMode = .auto,
        workflowToolTokens: Int = 0,
        workflowCount: Int = 0
    ) {
        self.breakdown = breakdown
        self.staticTokens = staticTokens
        self.memoryUpperTokens = memoryUpperTokens
        self.contextWindow = contextWindow
        self.disable = disable
        self.toolMode = toolMode
        self.workflowToolTokens = workflowToolTokens
        self.workflowCount = workflowCount
    }

    /// Compact "2.1K"-style token formatting shared by the hero and the
    /// delta ticker.
    static func format(tokens: Int) -> String {
        if tokens >= 1000 {
            let value = Double(tokens) / 1000.0
            return value >= 10
                ? "\(Int(value.rounded()))K"
                : String(format: "%.1fK", value)
        }
        return "\(tokens)"
    }

    /// Price `draft` against the persisted agent. MainActor because the
    /// compose pipeline reads `AgentManager` / `ToolRegistry`. Call this
    /// from state-change reactions (`.task(id:)`), never from a view body —
    /// compose can touch the agent DB.
    @MainActor
    static func compute(agentId: UUID, draft: Draft) -> AgentAbilityContextPreview {
        // Start from the persisted snapshot so non-draft fields (tool mode,
        // manual names, spawn pools, subagent gates, prompt) match the real
        // send path, then overlay the editor's local toggle values.
        let base = AgentConfigSnapshot.capture(agentId: agentId, modelOverride: draft.model)

        // The global memory switch is folded into `capture`'s memoryDisabled;
        // re-fold it against the draft value so a locally-flipped Memory
        // toggle can't claim injection the global switch forbids.
        let globalMemoryOn = MemoryConfigurationStore.load().enabled

        var autonomous = draft.autonomousConfig ?? base.autonomousConfig ?? .default
        if draft.autonomousConfig == nil {
            autonomous.enabled = draft.codeExecutionEnabled
        }
        let effectiveToolMode = draft.toolMode ?? base.toolMode
        let effectiveCollections = draft.knowledgeCollections ?? base.knowledgeCollections
        // `capture` never gives the Orchestrator or the Architect workflow
        // tools; a draft cannot either.
        let effectiveWorkflowToolNames =
            agentId == Agent.defaultId || agentId == Agent.architectId
            ? [] : (draft.workflowToolNames ?? base.workflowToolNames)

        let snapshot = AgentConfigSnapshot(
            agentId: agentId,
            toolsDisabled: !draft.toolsEnabled,
            globalToolsDisabled: base.globalToolsDisabled,
            memoryDisabled: !(draft.memoryEnabled && globalMemoryOn),
            autonomousConfig: autonomous,
            toolMode: effectiveToolMode,
            model: base.model,
            modelType: base.modelType,
            manualToolNames: draft.manualToolNames ?? base.manualToolNames,
            systemPrompt: base.systemPrompt,
            dbEnabled: draft.dbEnabled,
            renderChartEnabled: draft.renderChartEnabled,
            speakEnabled: draft.speakEnabled,
            searchMemoryEnabled: draft.searchMemoryEnabled,
            webSearchEnabled: draft.webSearchEnabled,
            selfSchedulingEnabled: draft.selfSchedulingEnabled,
            computerUseEnabled: draft.computerUseEnabled ?? base.computerUseEnabled,
            browserUseEnabled: draft.browserUseEnabled ?? base.browserUseEnabled,
            spawnDelegationEnabled: draft.spawnDelegationEnabled ?? base.spawnDelegationEnabled,
            imageEnabled: draft.imageEnabled ?? base.imageEnabled,
            videoEnabled: draft.videoEnabled ?? base.videoEnabled,
            spawnableAgentIDs: draft.spawnableAgentIDs ?? base.spawnableAgentIDs,
            spawnableAgentNames: base.legacySpawnableAgentNames,
            spawnConfiguration: draft.spawnConfiguration ?? base.spawnConfiguration,
            // Fold the draft flags with the persisted grant list the way
            // `capture` pre-folds them: no grants means no knowledge tools
            // or manifest regardless of the toggle.
            knowledgeEnabled: draft.knowledgeEnabled && !effectiveCollections.isEmpty,
            knowledgeCuratorEnabled: draft.knowledgeEnabled
                && draft.knowledgeCuratorEnabled
                && !effectiveCollections.isEmpty,
            knowledgeCollections: draft.knowledgeEnabled ? effectiveCollections : [],
            hasChannelPublishDestinations: base.hasChannelPublishDestinations,
            enabledAppleApps: draft.enabledAppleApps ?? base.enabledAppleApps,
            workflowToolNames: effectiveWorkflowToolNames,
            hasOrchestratorWorkflows: base.hasOrchestratorWorkflows,
            orchestratorTeam: base.orchestratorTeam,
            calculatorEnabled: draft.calculatorEnabled ?? base.calculatorEnabled,
            redactionToolsEnabled: draft.redactionToolsEnabled ?? base.redactionToolsEnabled,
            taskChecklistEnabled: draft.taskChecklistEnabled ?? base.taskChecklistEnabled,
            clarifyEnabled: draft.clarifyEnabled ?? base.clarifyEnabled,
            artifactsEnabled: draft.artifactsEnabled ?? base.artifactsEnabled,
            skillsEnabled: draft.skillsEnabled ?? base.skillsEnabled,
            workingFolderReadOnly: base.workingFolderReadOnly,
            codeModeEnabled: draft.codeModeEnabled ?? base.codeModeEnabled,
            orchestratorMode: base.orchestratorMode
        )

        // Mirror ChatView's optimistic execution-mode estimate: autonomous-on
        // reports sandbox mode even before the container registers tools, so
        // the estimate matches what the next send will most likely produce.
        let resolvedMode = ToolRegistry.shared.resolveExecutionMode(
            folderContext: nil,
            autonomousEnabled: autonomous.enabled
        )
        let executionMode: ExecutionMode =
            (autonomous.enabled && !resolvedMode.usesSandboxTools)
            ? .sandbox(hostRead: nil)
            : resolvedMode

        let context = SystemPromptComposer.composePreviewContext(
            snapshot: snapshot,
            executionMode: executionMode
        )
        let breakdown = ContextBreakdown.from(context: context)

        // Memory upper bound: only when the draft has it on, the global
        // switch allows it, AND the size-class auto-disable didn't kill it.
        let memoryAutoDisabled = context.contextDisable?.disabledMemory ?? false
        let memoryEffectivelyOn = draft.memoryEnabled && globalMemoryOn && !memoryAutoDisabled
        let memoryUpper =
            memoryEffectivelyOn
            ? MemoryConfigurationStore.load().validated().memoryBudgetTokens
            : 0

        let window = ContextSizeResolver.resolve(modelId: snapshot.model).contextLength

        let workflowNames = Set(effectiveWorkflowToolNames)
        let workflowTools = context.tools.filter {
            workflowNames.contains($0.function.name) || $0.function.name == RunWorkflowTool.toolName
        }

        return AgentAbilityContextPreview(
            breakdown: breakdown,
            staticTokens: breakdown.total,
            memoryUpperTokens: memoryUpper,
            contextWindow: window,
            disable: context.contextDisable,
            toolMode: effectiveToolMode,
            workflowToolTokens: ToolRegistry.shared.totalEstimatedTokens(for: workflowTools),
            workflowCount: workflowTools.filter { workflowNames.contains($0.function.name) }.count
        )
    }
}
