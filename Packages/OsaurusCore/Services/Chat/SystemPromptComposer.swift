//
//  SystemPromptComposer.swift
//  osaurus
//
//  Builder for structured system prompt assembly. Provides low-level
//  section-by-section composition plus the high-level `composeChatContext`
//  entry point that handles the full pipeline.
//

import Foundation
import os

private let toolResolveLog = Logger(subsystem: "ai.osaurus", category: "ToolResolve")

// MARK: - SystemPromptComposer

/// Assembles system prompt sections in order, producing both the rendered
/// prompt string and a `PromptManifest` for budget tracking and caching.
public struct SystemPromptComposer: Sendable {

    private var sections: [PromptSection] = []

    public init() {}

    // MARK: - Low-Level API

    public mutating func append(_ section: PromptSection) {
        guard !section.isEmpty else { return }
        sections.append(section)
    }

    public func render() -> String {
        PromptRenderer.render(sections)
    }

    /// Eval-scoped ablation hook: drop experiment-listed section ids
    /// after gated composition. No-op in production (`current == nil`)
    /// and for protected ids — see `PromptComposerExperiment`.
    mutating func applyExperimentAblation() {
        guard let experiment = PromptComposerExperimentScope.current,
            !experiment.dropSectionIds.isEmpty
        else { return }
        sections = experiment.filterSections(sections)
    }

    public func manifest() -> PromptManifest {
        PromptManifest(sections: sections.filter { !$0.isEmpty })
    }

    /// Append the platform + persona pair from a pre-captured snapshot
    /// without re-querying `AgentManager`. Used by `finalizeContext` and
    /// `composePreviewContext` so a single MainActor read services the
    /// whole compose pipeline.
    public mutating func appendBasePrompt(systemPrompt: String) {
        append(
            .static(
                id: PromptSectionID.platform,
                label: L("Platform"),
                content: SystemPromptTemplates.platformIdentity
            )
        )
        let effective = SystemPromptTemplates.effectivePersona(systemPrompt)
        append(.static(id: PromptSectionID.persona, label: L("Persona"), content: effective))
    }

    /// Replace the persona section in place (same position, same
    /// cacheability). No-op when the rendered content is unchanged, so a
    /// reconcile pass that agrees with the preview leaves the prefix bytes
    /// untouched. Appends when no persona section exists yet.
    mutating func replacePersona(systemPrompt: String) {
        let effective = SystemPromptTemplates.effectivePersona(systemPrompt)
        guard let index = sections.firstIndex(where: { $0.id == PromptSectionID.persona }) else {
            append(.static(id: PromptSectionID.persona, label: L("Persona"), content: effective))
            return
        }
        guard sections[index].content != effective else { return }
        sections[index] = .static(id: PromptSectionID.persona, label: L("Persona"), content: effective)
    }

    // MARK: - High-Level API

    /// Compose the full chat context: prompt + tools + manifest in one
    /// call. Backwards-compatible positional surface; new code should
    /// reach for the `ComposeRequest`-taking overload below so the
    /// 11-param tail doesn't have to grow further.
    @MainActor
    static func composeChatContext(
        agentId: UUID,
        executionMode: ExecutionMode,
        model: String? = nil,
        modelType: String? = nil,
        query: String = "",
        messages: [ChatMessage] = [],
        toolsDisabled: Bool = false,
        additionalToolNames: LoadedTools = [],
        frozenAlwaysLoadedNames: LoadedTools? = nil,
        frozenToolSpecs: [Tool]? = nil,
        frozenManifest: String? = nil,
        frozenSoul: String? = nil,
        trace: TTFTTrace? = nil,
        projectId: UUID? = nil
    ) async -> ComposedContext {
        await composeChatContext(
            ComposeRequest(
                agentId: agentId,
                executionMode: executionMode,
                model: model,
                modelType: modelType,
                query: query,
                messages: messages,
                toolsDisabled: toolsDisabled,
                additionalToolNames: additionalToolNames,
                frozenAlwaysLoadedNames: frozenAlwaysLoadedNames,
                frozenToolSpecs: frozenToolSpecs,
                frozenManifest: frozenManifest,
                frozenSoul: frozenSoul,
                trace: trace,
                projectId: projectId
            )
        )
    }

    /// Canonical entry point: every parameter rides on `ComposeRequest`
    /// so optional bits (trace, frozen snapshot, mid-session loaded
    /// names) stay grouped instead of trailing the signature.
    ///
    /// `request.query` is the effective user query for memory recall. If
    /// empty, the most recent `"user"` message in `request.messages` is used.
    /// Pass `additionalToolNames` so
    /// tools the agent loaded mid-session via `capabilities_load` survive
    /// across subsequent composes.
    @MainActor
    static func composeChatContext(_ request: ComposeRequest) async -> ComposedContext {
        let trace = request.trace
        trace?.mark("compose_context_start")
        if OrchestratorCapabilityExposure.current == .gateway,
            AgentManager.shared.effectiveOrchestratorMode(for: request.agentId) == .agent
        {
            await CapabilityIndexStore.prepare()
        }
        // One MainActor read services every downstream `effective*`
        // gate. Closes the race window the `PluginCreatorGate.Inputs`
        // comment used to apologise for.
        let snapshot = AgentConfigSnapshot.capture(
            agentId: request.agentId,
            requestToolsDisabled: request.toolsDisabled,
            modelOverride: request.model,
            modelTypeOverride: request.modelType,
            projectId: request.projectId
        )
        let composer = forChat(
            snapshot: snapshot,
            agentId: request.agentId,
            executionMode: request.executionMode
        )
        let result = await finalizeContext(
            composer: composer,
            snapshot: snapshot,
            agentId: request.agentId,
            executionMode: request.executionMode,
            query: resolveEffectiveQuery(query: request.query, messages: request.messages),
            messages: request.messages,
            additionalToolNames: request.additionalToolNames,
            frozenAlwaysLoadedNames: request.frozenAlwaysLoadedNames,
            frozenToolSpecs: request.frozenToolSpecs,
            frozenManifest: request.frozenManifest,
            frozenSoul: request.frozenSoul,
            trace: trace,
            recallsMemory: request.recallsMemory,
            forceCodeOnlyWorkspace: request.forceCodeOnlyWorkspace
        )
        trace?.mark("compose_context_done")
        return result
    }

    /// Derive the effective user query: prefer the explicit `query`, else
    /// the most recent user message text. Returns "" if neither is available.
    /// This feeds memory recall only; prompt and tool shape must not depend on
    /// query wording. A delegated task is searched without its contract, as
    /// memory stores it.
    static func resolveEffectiveQuery(query: String, messages: [ChatMessage]) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return DispatchEnvelope.withoutDelegationContract(trimmed) }
        for msg in messages.reversed() where msg.role == "user" {
            if let content = msg.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                !content.isEmpty
            {
                return DispatchEnvelope.withoutDelegationContract(content)
            }
        }
        return ""
    }

    /// Shared pipeline: assemble memory (returned separately) + resolve
    /// tools + build ComposedContext.
    ///
    /// Memory is intentionally NOT appended into the system prompt. It is
    /// surfaced on `ComposedContext.memorySection` so callers prepend it to
    /// the latest user message — that keeps the system prompt byte-stable
    /// across turns, which lets the MLX paged KV cache reuse the entire
    /// conversation prefix.
    @MainActor
    private static func finalizeContext(
        composer: SystemPromptComposer,
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        executionMode: ExecutionMode,
        query: String,
        messages: [ChatMessage],
        additionalToolNames: LoadedTools = [],
        frozenAlwaysLoadedNames: LoadedTools? = nil,
        frozenToolSpecs: [Tool]? = nil,
        frozenManifest: String? = nil,
        frozenSoul: String? = nil,
        trace: TTFTTrace? = nil,
        recallsMemory: Bool = true,
        forceCodeOnlyWorkspace: Bool = false
    ) async -> ComposedContext {
        let forceCodeOnlyWorkspace = forceCodeOnlyWorkspace || snapshot.codeModeEnabled
        var comp = composer
        // Memory and SOUL are independent — overlap their reads. Memory
        // does DB work; SOUL is a tiny file read; running them in
        // parallel keeps SOUL effectively free behind the memory hop.
        async let memoryAsync = resolveMemory(
            snapshot: snapshot,
            agentId: agentId,
            query: query,
            recallsMemory: recallsMemory,
            trace: trace
        )
        async let soulAsync = resolveSoul(
            snapshot: snapshot,
            agentId: agentId,
            executionMode: executionMode,
            frozenSoul: frozenSoul,
            trace: trace
        )
        let memorySection = await memoryAsync
        let soulSection = await soulAsync
        let toolset = await resolveToolset(
            snapshot: snapshot,
            agentId: agentId,
            executionMode: executionMode,
            additionalToolNames: additionalToolNames,
            frozenAlwaysLoadedNames: frozenAlwaysLoadedNames,
            frozenToolSpecs: frozenToolSpecs,
            frozenManifest: frozenManifest,
            trace: trace,
            forceCodeOnlyWorkspace: forceCodeOnlyWorkspace
        )
        reconcileOrchestratorAddendum(
            composer: &comp,
            snapshot: snapshot,
            executionMode: executionMode,
            toolset: toolset
        )
        appendGatedSections(
            composer: &comp,
            snapshot: snapshot,
            toolset: toolset,
            agentId: agentId,
            executionMode: executionMode,
            soulSection: soulSection,
            trace: trace,
            forceCodeOnlyWorkspace: forceCodeOnlyWorkspace
        )
        comp.applyExperimentAblation()
        let manifest = comp.manifest()
        debugLog("[Context] \(manifest.debugDescription)")

        // Prefill diagnostics: record the full composition breakdown so the
        // /tmp log shows where every system-prompt token comes from, plus the
        // tool-schema token cost and the static-prefix hash (identical hashes
        // across two fresh chats mean disk-L2 carryover SHOULD hit).
        if PrefillDebugLog.shared.isEnabled {
            let window = ContextSizeResolver.resolve(modelId: snapshot.model)
            let toolTokens = ToolRegistry.shared.totalEstimatedTokens(for: toolset.tools)
            // `source=` is the bound session source, the input every
            // source-scoped gate (channel publish tool, Where It Can Post)
            // resolves against. Logging it makes warmup/send parity directly
            // readable: two banners for one session must show the same source
            // and the same staticPrefixHash, and `source=nil` on any live
            // session's banner is itself the bug (an unbound compose path).
            let boundSource = ChatExecutionContext.currentSessionSource
                .map { String(describing: $0) } ?? "nil"
            PrefillDebugLog.shared.log(
                "==== COMPOSE model=\(snapshot.model) sizeClass=\(window.sizeClass) "
                    + "ctxLen=\(window.contextLength.map(String.init) ?? "?") "
                    + "source=\(boundSource) "
                    + "executionMode=\(executionMode) toolCount=\(toolset.tools.count) "
                    + "toolTokens≈\(toolTokens) "
                    + "systemPromptTokens≈\(manifest.totalEstimatedTokens) "
                    + "promptPlusTools≈\(manifest.totalEstimatedTokens + toolTokens) "
                    + "staticPrefixTokens≈\(manifest.staticPrefixTokens) "
                    + "staticPrefixHash=\(manifest.staticPrefixHash(tools: toolset.tools).prefix(16))\n"
                    + manifest.debugDescription
            )
            // Dump the rendered enabled-capabilities section verbatim so a
            // single run shows EXACTLY what the model sees (e.g. the tiered
            // `plugin/<id>` lines) — the token table above can't reveal the
            // text. Bounded: the manifest itself is capped.
            if let manifestText = manifest.section("enabledManifest")?.content,
                !manifestText.isEmpty
            {
                PrefillDebugLog.shared.log("---- ENABLED-MANIFEST (rendered)\n\(manifestText)")
            }
            for tool in toolset.tools {
                let signature = PromptPrefixHasher.hash(systemContent: "", tools: [tool])
                let tokens = ToolRegistry.shared.totalEstimatedTokens(for: [tool])
                PrefillDebugLog.shared.log(
                    "---- TOOL-SCHEMA name=\(tool.function.name) "
                        + "hash=\(signature) tokens≈\(tokens)"
                )
            }
        }

        emitToolDiagnostics(
            snapshot: snapshot,
            toolset: toolset,
            executionMode: executionMode,
            frozenAlwaysLoadedNames: frozenAlwaysLoadedNames,
            additionalToolNames: additionalToolNames,
            trace: trace
        )
        let rendered = comp.render()
        trace?.set("systemPromptChars", rendered.count)
        trace?.set("toolCount", toolset.tools.count)
        return ComposedContext(
            prompt: rendered,
            manifest: manifest,
            tools: toolset.tools,
            toolTokens: ToolRegistry.shared.totalEstimatedTokens(for: toolset.tools),
            memorySection: memorySection,
            alwaysLoadedNames: toolset.alwaysLoadedNames,
            initialToolSpecs: toolset.sessionBaselineTools,
            cacheHint: manifest.staticPrefixHash(tools: toolset.tools),
            staticPrefix: manifest.staticPrefixContent,
            contextDisable: toolset.contextDisable,
            enabledManifest: toolset.enabledManifest,
            soul: soulSection,
            codeOnlyWorkspace: !toolset.effectiveToolsOff
                && isCodeOnlyAutoWorkspace(
                    toolMode: snapshot.toolMode, executionMode: executionMode, force: forceCodeOnlyWorkspace)
        )
    }

    /// True when a request composes the lean code-only workspace surface:
    /// auto tool mode, a host folder, and a code-only classification (or
    /// the agent's Code Mode).
    static func isCodeOnlyAutoWorkspace(
        toolMode: ToolSelectionMode,
        executionMode: ExecutionMode,
        force: Bool
    ) -> Bool {
        guard toolMode != .manual, case .hostFolder(let folder) = executionMode else { return false }
        return folder.isCodeOnlyWorkspace || force
    }

    /// True when a sandbox run is in Code Mode (auto tool mode only). There
    /// is no folder to classify, so only the agent's setting or a forced
    /// delegation turns it on, and only the web tools are deferred:
    /// `share_artifact` is how a sandbox deliverable reaches the user.
    static func isCodeModeSandbox(
        toolMode: ToolSelectionMode,
        executionMode: ExecutionMode,
        force: Bool
    ) -> Bool {
        force && toolMode != .manual && executionMode.usesSandboxTools
    }

    /// Per-turn memory snippet, or nil when memory is disabled (either
    /// at the agent level or auto-off via the size-class). Pass the latest
    /// query through so retrieval can rank pinned, episode, and
    /// transcript memory. The memory block is injected into the user message
    /// instead of the system prompt, so query-specific recall does not
    /// destabilize the static system/tool cache prefix. Nil for a
    /// host-authored turn (`recallsMemory == false`), which has no user query.
    @MainActor
    private static func resolveMemory(
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        query: String,
        recallsMemory: Bool,
        trace: TTFTTrace?
    ) async -> String? {
        guard recallsMemory else { return nil }
        let window = ContextSizeResolver.resolve(modelId: snapshot.model)
        // Tiny-context models can't spare room for memory at all — hard skip
        // for both lanes, regardless of project sharing.
        guard !window.sizeClass.disablesMemory else { return nil }
        trace?.mark("memory_start")
        // The agent's own memory lane still honors the agent's toggle. The
        // project lane is assembled even when the agent has memory off:
        // every chat in a project recalls the project's shared memory.
        let recall = await MemoryCoordinator.shared.recall(
            MemoryRecallRequest(
                agentId: agentId.uuidString,
                query: query,
                projectId: snapshot.projectId,
                includeAgentLane: !snapshot.memoryDisabled
            )
        )
        trace?.mark("memory_done")
        return recall.text
    }

    // MARK: - SOUL Assembly

    /// 8 KB cap for `~/SOUL.md` content surfaced into the prompt. Past
    /// this size the file's value-per-token plummets and the agent is
    /// almost certainly stashing transient context that belongs in
    /// memory or AGENTS.md, not the soul. Caps live next to the read so
    /// PR2's bootstrap seed and PR3's advert don't have to re-derive it.
    static let soulMaxBytes: Int = 8 * 1024

    /// Tighter SOUL byte budget for tiny-context models (Apple Foundation,
    /// ~4K window). The default 8K cap is twice the entire window, so the
    /// agent's own notes would crowd out the user's turn. Session-constant
    /// (driven by the resolved model's size class) → KV-cache safe.
    static let soulTinyMaxBytes: Int = 1 * 1024

    /// Mid-tier SOUL byte budget for small-context models (~8K window).
    /// The default 8 KB cap is ~2K tokens — a quarter of the whole window
    /// — so `.small` gets 2 KB: enough for real preferences, not enough to
    /// crowd out the user's turn. Session-constant → KV-cache safe.
    static let soulSmallMaxBytes: Int = 2 * 1024

    /// Marker appended on its own line after a truncation so the model
    /// knows the agent's soul was clipped (don't extrapolate from the
    /// trailing line as if it were the natural end of the file).
    static let soulTruncationMarker = "... (truncated)"

    /// Read SOUL.md from the agent's host-mounted home, trim, and cap
    /// at `soulMaxBytes` on a line boundary. Returns `nil` when the
    /// file is missing, unreadable, or trims to empty — the composer's
    /// existing `PromptSection.isEmpty` filter then drops the section
    /// without an explicit gate at the call-site.
    ///
    /// Sync because the read is a tiny local file and the preview path
    /// (`composePreviewContext`) is itself sync; the async `resolveSoul`
    /// wrapper just adds trace marks. Errors are swallowed and logged —
    /// a missing/corrupt SOUL must never block compose.
    static func loadSoulContent(linuxName: String, maxBytes: Int = soulMaxBytes) -> String? {
        let home = OsaurusPaths.containerAgentDir(linuxName)
        let url = home.appendingPathComponent("SOUL.md", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // The guest controls this file: a symlink (to a host file or
        // another agent's home) must never be followed into the prompt.
        // One byte past the budget is enough for `capSoulContent` to see
        // the overflow; a split trailing UTF-8 sequence decodes to U+FFFD
        // and falls past the line-boundary cut.
        guard let data = SandboxAgentPathScope.readContained(url, within: home, maxBytes: maxBytes + 1)
        else {
            debugLog("[Soul] refused or unreadable: \(url.path)")
            return nil
        }
        let raw = String(decoding: data, as: UTF8.self)
        let capped = capSoulContent(raw, maxBytes: maxBytes)
        let trimmed = capped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Truncate `raw` at the nearest line boundary at or before the
    /// `soulMaxBytes` UTF-8 byte budget and append `soulTruncationMarker`
    /// on its own line. No-op when the input already fits.
    ///
    /// When no newline exists in the budget (single huge line — not a
    /// realistic shape for a markdown soul, but possible in principle)
    /// we hard-cut at the budget and still append the marker on a new
    /// line so the model sees the truncation signal regardless.
    static func capSoulContent(_ raw: String, maxBytes: Int = soulMaxBytes) -> String {
        let utf8 = Array(raw.utf8)
        guard utf8.count > maxBytes else { return raw }
        // Cutoff = byte index of the last `\n` within the budget + 1
        // (so the slice keeps the newline). Falls back to a hard cut
        // at the budget when no newline is reachable.
        let lastNewline = utf8.prefix(maxBytes)
            .lastIndex(of: UInt8(ascii: "\n"))
        let cutoff = lastNewline.map { $0 + 1 } ?? maxBytes
        let prefix = String(decoding: utf8.prefix(cutoff), as: UTF8.self)
        // Hard-cut prefix may not end on `\n`; force one so the marker
        // always reads as its own line below the soul content.
        let separator = prefix.hasSuffix("\n") ? "" : "\n"
        return prefix + separator + soulTruncationMarker
    }

    /// Per-turn SOUL snippet, or nil when not in sandbox mode or the
    /// file is missing/empty. Mirrors `resolveMemory` shape (gate +
    /// trace marks) so a future async-only soul source can slot in
    /// without changing the call-site.
    ///
    /// `frozenSoul` mirrors `frozenManifest`: when the session captured a
    /// turn-1 value it is echoed verbatim so a mid-session `SOUL.md` edit
    /// can't rewrite the static prefix (the file's own contract says edits
    /// apply on the next session). `nil` means "read fresh now".
    @MainActor
    private static func resolveSoul(
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        executionMode: ExecutionMode,
        frozenSoul: String? = nil,
        trace: TTFTTrace?
    ) async -> String? {
        guard executionMode.usesSandboxTools else { return nil }
        if let frozenSoul {
            trace?.set("soulSource", "frozen")
            return frozenSoul
        }
        trace?.mark("soul_start")
        let linuxName = SandboxAgentProvisioner.linuxName(for: agentId.uuidString)
        let cap = soulCap(forModel: snapshot.model)
        let content = loadSoulContent(linuxName: linuxName, maxBytes: cap)
        trace?.mark("soul_done")
        return content
    }

    /// SOUL byte budget for a model, stepped by size class (`.tiny` 1 KB,
    /// `.small` 2 KB, `.normal` 8 KB). Pure + session-constant (size class
    /// is fixed for a session's model) so both the send and preview paths
    /// agree and the result is KV-cache stable.
    private static func soulCap(forModel modelId: String?) -> Int {
        let window = ContextSizeResolver.resolve(modelId: modelId)
        switch window.sizeClass {
        case .tiny: return soulTinyMaxBytes
        case .small: return soulSmallMaxBytes
        case .normal:
            // A large-window model that still prefers the compact prompt
            // (local, ≤ param ceiling) gets the small budget — a verbose SOUL
            // is more per-step tokenization cost than it can afford.
            return window.prefersCompactPrompt ? soulSmallMaxBytes : soulMaxBytes
        }
    }

    /// Whether tools are suppressed for this compose.
    ///
    /// The per-agent "Tools" toggle (Configure tab) is a chat-only kill-switch.
    /// In sandbox mode the user has already made an explicit execution grant via
    /// Autonomous Execution (that's what resolves the mode to `.sandbox` in the
    /// first place), so the sandbox tool surface — and the operational baseline
    /// the agent loop needs to drive it — stays exposed even when that per-agent
    /// toggle is off.
    ///
    /// Two signals are NOT overridable and win in every mode:
    ///   - `globalToolsDisabled`: an explicit request/surface kill-switch.
    ///   - `sizeClassDisablesTools`: the small-context auto-disable, a hard
    ///     capability limit.
    static func resolveEffectiveToolsOff(
        toolsDisabled: Bool,
        globalToolsDisabled: Bool,
        sizeClassDisablesTools: Bool,
        executionMode: ExecutionMode
    ) -> Bool {
        if globalToolsDisabled || sizeClassDisablesTools { return true }
        // Global switch is excluded above, so `toolsDisabled` now reflects the
        // per-agent Tools toggle alone — which sandbox mode overrides.
        return toolsDisabled && !executionMode.usesSandboxTools
    }

    /// Assemble every tool-axis decision for the request: size-class
    /// auto-disable, final tool set, always-loaded snapshot, and the frozen
    /// enabled-capabilities manifest.
    @MainActor
    private static func configuredSpawnPools(
        snapshot: AgentConfigSnapshot
    ) -> (
        agents: [UUID],
        launcherModelOverride: String?,
        workspaceAgents: [WorkspaceAgentRef]
    ) {
        if let frozen = snapshot.spawnConfiguration {
            return (
                agents: frozen.agentIDs,
                launcherModelOverride: frozen.launcherModelOverride,
                workspaceAgents: frozen.workspaceAgents
            )
        }
        let config = SubagentConfigurationStore.snapshot()
        let isDefault = snapshot.agentId == Agent.defaultId
        let settings = AgentManager.shared.agent(for: snapshot.agentId)?.settings
        return (
            agents: SubagentToolVisibility.effectiveSpawnableAgents(
                isDefault: isDefault,
                config: config,
                perAgentEnabled: snapshot.spawnDelegationEnabled,
                perAgentTargets: snapshot.spawnableAgentIDs
            ),
            launcherModelOverride: SubagentToolVisibility.effectiveSubagentModel(
                capabilityId: SubagentCapabilityRegistry.spawn.id,
                isDefault: isDefault,
                config: config,
                settings: settings
            ),
            workspaceAgents: SubagentToolVisibility.effectiveSpawnableWorkspaceAgents(
                isDefault: isDefault,
                config: config,
                perAgentEnabled: snapshot.spawnDelegationEnabled,
                perAgentTargets: snapshot.spawnableWorkspaceAgents
            )
        )
    }

    @MainActor
    private static func resolveToolset(
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        executionMode: ExecutionMode,
        additionalToolNames: LoadedTools,
        frozenAlwaysLoadedNames: LoadedTools?,
        frozenToolSpecs: [Tool]?,
        frozenManifest: String? = nil,
        trace: TTFTTrace?,
        forceCodeOnlyWorkspace: Bool = false
    ) async -> ResolvedToolset {
        // Auto-disable for small-context models (Foundation et al.).
        // OR into the agent's flags so every downstream gate (preflight,
        // skills, agent loop, capability nudge, model family, plugin
        // creator) cascades correctly without each gate having to know
        // about the size class itself.
        let window = ContextSizeResolver.resolve(modelId: snapshot.model)
        let effectiveToolsOff = resolveEffectiveToolsOff(
            toolsDisabled: snapshot.toolsDisabled,
            globalToolsDisabled: snapshot.globalToolsDisabled,
            sizeClassDisablesTools: window.sizeClass.disablesTools,
            executionMode: executionMode
        )
        let contextDisable = ContextDisableInfo.from(
            sizeClass: window.sizeClass,
            modelId: snapshot.model,
            contextLength: window.contextLength,
            agentToolsOff: snapshot.toolsDisabled,
            agentMemoryOff: snapshot.memoryDisabled
        )
        if contextDisable != nil {
            trace?.set("contextSizeClass", String(describing: window.sizeClass))
        }

        let configuredSpawn = configuredSpawnPools(snapshot: snapshot)
        let spawnTargets =
            effectiveToolsOff
            ? .empty
            : await SpawnDescriptors.resolveForRequest(
                agentIDs: configuredSpawn.agents,
                launcherModelOverride: configuredSpawn.launcherModelOverride,
                workspaceAgents: configuredSpawn.workspaceAgents
            )

        trace?.mark("resolve_tools_start")
        let resolvedTools = resolveTools(
            snapshot: snapshot,
            executionMode: executionMode,
            toolsDisabled: effectiveToolsOff,
            additionalToolNames: additionalToolNames,
            frozenAlwaysLoadedNames: frozenAlwaysLoadedNames,
            frozenToolSpecs: frozenToolSpecs,
            spawnTargets: spawnTargets,
            forceCodeOnlyWorkspace: forceCodeOnlyWorkspace
        )
        trace?.mark("resolve_tools_done")
        let alwaysLoadedNames = resolveAlwaysLoadedNames(
            tools: resolvedTools,
            executionMode: executionMode,
            frozenAlwaysLoadedNames: frozenAlwaysLoadedNames
        )

        let enabledManifest = resolveEnabledManifest(
            snapshot: snapshot,
            agentId: agentId,
            tools: resolvedTools,
            executionMode: executionMode,
            effectiveToolsOff: effectiveToolsOff,
            frozenManifest: frozenManifest,
            trace: trace
        )

        return ResolvedToolset(
            tools: resolvedTools,
            sessionBaselineTools: frozenToolSpecs ?? resolvedTools,
            enabledManifest: enabledManifest,
            alwaysLoadedNames: alwaysLoadedNames,
            spawnTargets: spawnTargets,
            contextDisable: contextDisable,
            sizeClass: window.sizeClass,
            effectiveToolsOff: effectiveToolsOff,
            capabilityPromptSectionsEnabled: true,
            prefersCompactPrompt: window.prefersCompactPrompt
        )
    }

    /// Render the complete loadable enabled-capabilities manifest section for
    /// this session, frozen at session start. Returns the rendered section body
    /// (dynamic tools + plugin skills + standalone skills) or `nil` when the
    /// section is gated off or has no content.
    ///
    /// The manifest is a static prefix section, so this is gated only on
    /// session-constant facts — auto mode, tools enabled, and a capability
    /// loader present in the schema. Custom chat publishes the unified
    /// `capabilities` gateway; compatibility surfaces may publish the legacy
    /// loader. The deliberately-dropped
    /// trivial-input gate keeps the static prefix byte-identical across
    /// turns. A non-`nil` `frozenManifest` is reused verbatim so turn 2+
    /// never recompute or reorder; `nil` means "freeze fresh now".
    @MainActor
    private static func resolveEnabledManifest(
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        tools: [Tool],
        executionMode: ExecutionMode,
        effectiveToolsOff: Bool,
        frozenManifest: String? = nil,
        trace: TTFTTrace?
    ) -> String? {
        let schemaNames = Set(tools.map(\.function.name))
        // No `usesHostFolderTools` condition here. PR #2300 excluded folder
        // mode with the one-line rationale "host-folder agents retain their
        // workspace-only prompt" — but this guard doesn't trim folder-redundant
        // entries, it deletes the ENTIRE manifest, MCP and plugin ids included.
        // A custom agent set up for "research the web and save files to my
        // folder" — folder attached, MCP servers connected — composed a prompt
        // with zero mention that any of its capabilities existed; the model's
        // only route was a blind `capabilities` search it had no reason to
        // issue with the right terms (reported live: agents "can't find"
        // connected Exa/fetch MCP tools). The `capabilities` gateway is
        // already in the folder-mode schema and loads work in folder mode;
        // the model just was never told what to load.
        guard snapshot.toolMode == .auto, !effectiveToolsOff,
            let capabilityNames = capabilityToolNames(inSchema: schemaNames),
            schemaNames.contains(capabilityNames.load)
        else { return nil }
        // The Default agent carries `capabilities_load` only to lazy-load its
        // deferred configure write tools on small local models. Its own
        // system-prompt addendum already enumerates the configure surface, so
        // the enabled-capabilities manifest would be redundant bloat that
        // cancels the prefill saved by deferring the writes — skip it.
        guard agentId != Agent.defaultId else { return nil }
        if let frozenManifest {
            trace?.set("enabledManifestSource", "frozen")
            return frozenManifest
        }
        let skillsOn = snapshot.skillsEnabled
        let groups = deriveEnabledManifest(
            agentId: agentId,
            includeAgentChannelTools: false,
            skillRecency: skillsOn ? SkillUsageStore.shared.lastUsed(by: agentId) : [:]
        )
        let hasTools = groups.contains { !$0.tools.isEmpty }
        // Without the Skills ability the manifest exists only for an agent
        // with an assigned dynamic tool (#2250's minimal surface); it may then
        // list related and standalone skills.
        guard skillsOn || hasTools else { return nil }
        // `prefersCompactPrompt` already folds the small/tiny-window cases
        // (existing behaviour) and the local-small-model case (large window,
        // ≤ param ceiling). Compact tiers the manifest to one `plugin/<id>`
        // line per plugin (the model loads the id to expand the group) and
        // drops the worked example — so cold first-turn prefill stays bounded
        // as installed plugins grow, while every plugin stays visible.
        let compact = ContextSizeResolver.resolve(modelId: snapshot.model).prefersCompactPrompt
        // With Skills on, an agent with no dynamic tools still gets its
        // skills, but only a short list (#2250 keeps that prompt lean); the
        // rest is one "search for more" line.
        let section = SystemPromptTemplates.enabledCapabilitiesManifest(
            groups: groups,
            compact: compact,
            names: capabilityNames,
            skillCap: !skillsOn || (hasTools && !compact)
                ? SystemPromptTemplates.enabledManifestSkillCap
                : SystemPromptTemplates.leanManifestSkillCap
        )
        if section != nil {
            let toolCount = groups.reduce(0) { $0 + $1.tools.count }
            trace?.set("enabledManifest", String(toolCount))
            trace?.set("enabledManifestSource", "fresh")
        }
        return section
    }

    /// Resolve the capability search/load names actually published to this
    /// request. Prefer the unified chat gateway when both contracts exist.
    static func capabilityToolNames(
        inSchema schemaNames: Set<String>
    ) -> SystemPromptTemplates.CapabilityToolNames? {
        if schemaNames.contains("capabilities") { return .gateway }
        if schemaNames.contains("capabilities_load")
            || schemaNames.contains("capabilities_discover")
        {
            return .legacy
        }
        return nil
    }

    /// Append the plugin-authoring contract on both prompt architectures: the
    /// lean custom-agent path and the full compatibility path. Keeping the gate
    /// here prevents an early return in either architecture from hiding the
    /// recipe while `sandbox_plugin_register` is callable (or first-use
    /// provisioning is pending).
    @MainActor
    private static func appendPluginCreatorSection(
        composer: inout SystemPromptComposer,
        snapshot: AgentConfigSnapshot,
        effectiveToolsOff: Bool,
        executionMode: ExecutionMode,
        prefersCompactPrompt: Bool,
        trace: TTFTTrace?
    ) {
        let gateInputs = PluginCreatorGate.Inputs(
            effectiveToolsOff: effectiveToolsOff,
            sandboxAvailable: executionMode.usesSandboxTools || snapshot.autonomousEnabled,
            canCreatePlugins: snapshot.canCreatePlugins
        )
        guard PluginCreatorGate.shouldInject(gateInputs) else { return }

        let instructions = pluginCreatorInstructions(
            prefersCompactPrompt: prefersCompactPrompt,
            hostWritableCombined: executionMode.allowsHostWriteTools
        )
        composer.append(
            .static(
                id: "pluginCreator",
                label: L("Plugin Creator"),
                content: PluginCreatorGate.section(instructions: instructions)
            )
        )
        trace?.set("pluginCreatorInjected", "1")
    }

    static func pluginCreatorInstructions(
        prefersCompactPrompt: Bool,
        hostWritableCombined: Bool
    ) -> String {
        prefersCompactPrompt
            ? SystemPromptTemplates.pluginCreatorInstructionsCompactBody(
                hostWritableCombined: hostWritableCombined
            )
            : SystemPromptTemplates.pluginCreatorInstructionsBody(
                hostWritableCombined: hostWritableCombined
            )
    }

    /// Append every gated "deterministic" prompt section given the
    /// resolved tool set.
    ///
    /// Order is deliberate — cross-cutting rules first, harness second,
    /// mode-specific capability third, recovery path last, dynamics
    /// finally. Pre-platform/persona happens in `forChat`. The full
    /// rendered prompt looks like:
    ///
    ///   1. platform                  (forChat)
    ///   2. persona                   (forChat)
    ///   3. soul                      static, sandbox-only, frozen per session
    ///   4. selfImprovement           static, sandbox-only (canCreatePlugins-aware)
    ///   5. agentDB                   static framing, gated on dbEnabled
    ///   6. modelFamilyGuidance       static, every family (default for .other)
    ///   7. grounding                 static, gated on tools present
    ///   8. codeStyle                 static, gated on file-edit tools
    ///   9. riskAware                 static, gated on file-mutation tools
    ///  10. secretHandling            static, sandbox-only
    ///  11. computerUse               static, gated on computer_use in schema
    ///  12. agentLoopGuidance         static, gated on loop tools in schema
    ///  13. sandbox / folderContext   static framing, mode-specific, gated on tools on
    ///  14. capabilityNudge           static, gated on capabilities_discover
    ///                                (sandbox: build-ladder variant, canCreatePlugins-aware)
    ///  15. enabledManifest           static, frozen, gated on capabilities_load
    ///                                (all enabled tools + plugin skills + standalone skills)
    ///  16. skillsGovern              static body, only for verbose manifests
    ///                                with a skill-governed tool group
    ///  17. pluginCreator             static, injected when plugin creation is enabled
    ///                                (session-constant gate — joins the cached prefix)
    ///  18. agentDBSchema             dynamic, live schema snapshot (mutates mid-session)
    ///  19. sandboxState              dynamic, installed packages + secrets (mutate mid-session)
    ///  20. sandboxUnavailable        dynamic, gated on registrar failure
    ///  21. channelDestinations       dynamic, source-scoped publish bindings
    ///
    /// Statics come before dynamics so the cached prefix
    /// (`PromptManifest.staticPrefixContent`) reaches as far as possible —
    /// every static section above the first dynamic break joins the
    /// KV-cache reuse window. The `agentDB`/`sandbox` framing is static while
    /// their mutable state (`agentDBSchema`/`sandboxState`) rides in the
    /// dynamic block, so schema changes, package installs, and new secrets
    /// stay fresh turn-to-turn without invalidating the cached prefix.
    ///
    /// Shared between the real send path (`finalizeContext`) and the sync
    /// preview path (`composePreviewContext`) so the welcome-screen budget
    /// popover lists the same sections the next send will produce, modulo
    /// the dynamic ones it can't price ahead of time.
    ///
    /// Skills are intentionally NOT injected here — they're discovered via
    /// `capabilities_discover` and pulled in via `capabilities_load` instead.
    /// Surfacing every enabled skill in the system prompt routinely blew
    /// the budget on small-context models (55k+ tokens with reference
    /// inlining); the loader path keeps the schema small and lets the
    /// model decide which skill bodies it actually needs.
    ///
    /// `soulSection` is passed in (rather than re-read here) because the
    /// read needs to happen once per compose — `finalizeContext` calls
    /// `resolveSoul`, the preview path calls `loadSoulContent` directly.
    @MainActor
    private static func appendGatedSections(
        composer: inout SystemPromptComposer,
        snapshot: AgentConfigSnapshot,
        toolset: ResolvedToolset,
        agentId: UUID,
        executionMode: ExecutionMode,
        soulSection: String? = nil,
        trace: TTFTTrace? = nil,
        allowBlockingDBOpen: Bool = true,
        forceCodeOnlyWorkspace: Bool = false
    ) {
        let forceCodeOnlyWorkspace = forceCodeOnlyWorkspace || snapshot.codeModeEnabled
        let tools = toolset.tools
        let effectiveToolsOff = toolset.effectiveToolsOff
        let resolvedNames = Set(tools.map { $0.function.name })
        let baselineNames = Set(toolset.sessionBaselineTools.map { $0.function.name })
        let channelDestinationsSection: String?
        if !effectiveToolsOff, resolvedNames.contains(AgentChannelPublishTool.toolName) {
            channelDestinationsSection = Self.channelDestinationsSection(
                bindings: AgentChannelAutoDestinationResolver.effectiveConfiguration()
                    .usableBindings(
                        agentId: agentId,
                        source: ChatExecutionContext.currentSessionSource
                    ),
                source: ChatExecutionContext.currentSessionSource
            )
        } else {
            channelDestinationsSection = nil
        }
        // The Orchestrator's routes say "`run_workflow` with that agent's
        // name", and its schema says nothing about who is on the team, so a
        // calendar ask needs the model to guess a teammate exists. Listing
        // the captured catalog (like the knowledge grants below) names them.
        // Static: the team is session-constant; an edit re-renders it.
        if snapshot.isRouterOrchestrator, !effectiveToolsOff,
            resolvedNames.contains(RunWorkflowTool.toolName),
            let team = SystemPromptTemplates.orchestratorTeam(snapshot.orchestratorTeam)
        {
            composer.append(.static(id: "orchestratorTeam", label: L("Team"), content: team))
        }
        // Production's default harness contract is intentionally small.
        // Tool schemas are the operational source of truth; security is
        // enforced by path validation, Seatbelt, and the VM boundary rather
        // than repeated prompt policy. Rich feature guidance remains
        // schema-gated on non-workspace/configuration surfaces.
        if !snapshot.isRouterOrchestrator
            || executionMode.usesHostFolderTools
            || executionMode.usesSandboxTools
        {
            let capabilityNames = Self.capabilityToolNames(inSchema: resolvedNames)
            var sandboxStateSection: String?
            var agentDBSchemaSection: String?
            // The working-directory framing tells the model to use the
            // workspace tools, so it renders only when the schema has one.
            // The Orchestrator with a folder attached has none: its addendum
            // says the folder exists and that a worker does the file work.
            let hasWorkspaceTools = !resolvedNames.isDisjoint(with: ToolRegistry.coreWorkspaceToolNames)

            if executionMode.usesSandboxTools, let soulSection {
                composer.append(
                    .static(
                        id: "soul",
                        label: "Soul",
                        content: SystemPromptTemplates.soulSection(
                            soulSection,
                            names: capabilityNames ?? .legacy
                        )
                    )
                )
            }
            if !effectiveToolsOff, hasWorkspaceTools, executionMode.usesSandboxTools {
                let home = OsaurusPaths.inContainerAgentHome(
                    SandboxAgentProvisioner.linuxName(for: agentId.uuidString)
                )
                let codeMode = Self.isCodeModeSandbox(
                    toolMode: snapshot.toolMode, executionMode: executionMode, force: forceCodeOnlyWorkspace)
                let deferredWeb: Set<String> =
                    codeMode && snapshot.webSearchEnabled && !baselineNames.contains("web_search")
                    ? ["web_search"] : []
                let closingLine =
                    codeMode
                    ? "Code mode: scaffold and change code here, and share each file the user needs "
                        + "with `share_artifact`; the sandbox is not visible to them."
                        + (SystemPromptTemplates.deferredWorkspaceToolsLine(deferredWeb).map { " " + $0 } ?? "")
                    : SystemPromptTemplates.folderDocumentFormatsLine
                composer.append(
                    .static(
                        id: "sandbox",
                        label: L("Working Directory"),
                        content:
                            "## Working directory\n**Path:** \(home)\n"
                            + "This run is isolated in the VM. Host folders are unavailable. "
                            + "Use paths relative to this directory. "
                            + "Osaurus capability ids are separate from sandbox programs and libraries: "
                            + "check programs/libraries with shell_run, and install exact missing package "
                            + "names with sandbox_install. "
                            + "Use the workspace tools to complete requested work now; "
                            + "do not only describe or promise it. "
                            + "After creating or changing runnable code, run an available "
                            + "syntax/build/test/behavior check before saying it works; a successful "
                            + "file mutation proves only that bytes were saved. "
                            + SystemPromptTemplates.batchReadLine + " "
                            + closingLine
                    )
                )
                let state = SystemPromptTemplates.sandboxState(
                    secretNames: CredentialResolver.availableKeys(agentId: agentId),
                    installedPackages: SandboxPackageManifest.shared.installed(
                        agentId: agentId.uuidString
                    )
                )
                if !state.isEmpty {
                    sandboxStateSection = state
                }
            } else if !effectiveToolsOff, hasWorkspaceTools, let folder = executionMode.folderContext {
                let codeOnly = Self.isCodeOnlyAutoWorkspace(
                    toolMode: snapshot.toolMode, executionMode: executionMode, force: forceCodeOnlyWorkspace)
                composer.append(
                    .static(
                        id: "folderContext",
                        label: L("Working Directory"),
                        content: SystemPromptTemplates.leanFolderContext(
                            from: folder,
                            toolNames: baselineNames,
                            forceCodeOnly: forceCodeOnlyWorkspace,
                            deferredLoadableNames: codeOnly
                                ? Self.workspaceDeferredLoadableNames(snapshot: snapshot, baselineNames: baselineNames)
                                : []
                        )
                    )
                )
            }
            if !effectiveToolsOff,
                snapshot.dbEnabled,
                !resolvedNames.isDisjoint(with: agentDBToolNames)
            {
                let schema = Self.renderSchemaSnapshot(
                    agentId: agentId,
                    allowOpen: allowBlockingDBOpen
                )
                if !schema.isEmpty {
                    agentDBSchemaSection = schema
                }
            }

            // Keep the lean custom-agent contract: expose only the frozen
            // enabled-capabilities manifest needed to use assigned plugins.
            // Rich grounding/nudge/model-family guidance remains off this
            // path. Folder mode is deliberately NOT excluded — the workspace
            // prompt stays lean, but a folder-attached agent still needs to
            // be told its MCP/plugin/skill capabilities exist (see the guard
            // rationale in `resolveEnabledManifest`).
            if !snapshot.isRouterOrchestrator,
                !effectiveToolsOff,
                let capabilityNames,
                let manifestSection = toolset.enabledManifest,
                !manifestSection.isEmpty
            {
                composer.append(
                    .static(
                        id: "enabledManifest",
                        label: L("Enabled Capabilities"),
                        content: manifestSection
                    )
                )
                if SystemPromptTemplates.enabledManifestNeedsSkillGovernance(
                    manifestSection,
                    compact: toolset.prefersCompactPrompt
                ) {
                    composer.append(
                        .static(
                            id: "skillsGovern",
                            label: L("Skills that govern tool groups"),
                            content: SystemPromptTemplates.skillsGovernToolGroups(
                                names: capabilityNames
                            )
                        )
                    )
                }
            }

            // Delegation guidance enumerates a custom agent's request-local
            // ACTUAL agents, the names its `run_workflow` schema accepts, so
            // the prompt and the callable tool can never disagree. The schema
            // carries names only; this block is where the model reads each
            // agent's description to pick one. It joins the cached prefix
            // until a list edit re-renders it (a one-time bust, like the
            // other config-driven sections). HTTP parity is automatic: both
            // surfaces compose through here. The Orchestrator's roster is its
            // Team section.
            if !snapshot.isRouterOrchestrator, !effectiveToolsOff,
                resolvedNames.contains(RunWorkflowTool.toolName)
            {
                composer.append(
                    .static(
                        id: "spawn",
                        label: L("Subagents"),
                        content: SystemPromptTemplates.delegationGuidance(
                            agents: toolset.spawnTargets.agents.filter { $0.id != snapshot.agentId },
                            workspaceAgents: toolset.spawnTargets.workspaceAgents,
                            launcherHasFolder: executionMode.usesHostFolderTools
                        )
                    )
                )
            }

            appendPluginCreatorSection(
                composer: &composer,
                snapshot: snapshot,
                effectiveToolsOff: effectiveToolsOff,
                executionMode: executionMode,
                prefersCompactPrompt: toolset.prefersCompactPrompt,
                trace: trace
            )
            appendUntrustedContentSection(
                composer: &composer, effectiveToolsOff: effectiveToolsOff, resolvedNames: resolvedNames)

            // Dynamics follow every static section so the frozen manifest
            // remains inside the reusable KV prefix.
            if let agentDBSchemaSection {
                composer.append(
                    .dynamic(
                        id: "agentDBSchema",
                        label: L("Agent DB Schema"),
                        content: agentDBSchemaSection
                    )
                )
            }
            if let sandboxStateSection {
                composer.append(
                    .dynamic(
                        id: "sandboxState",
                        label: L("Sandbox State"),
                        content: sandboxStateSection
                    )
                )
            }
            if let channelDestinationsSection {
                composer.append(
                    .dynamic(
                        id: "channelDestinations",
                        label: L("Where It Can Post"),
                        content: channelDestinationsSection
                    )
                )
            }
            appendSandboxUnavailableNotice(
                composer: &composer,
                snapshot: snapshot,
                agentId: agentId,
                executionMode: executionMode,
                trace: trace
            )
            return
        }

        // Mid-session-mutable content captured while building the static
        // framing, but emitted LATER as dynamic sections (after the static
        // prefix break) so a schema change, package install, or new secret
        // mid-session stays fresh without rewriting the cached KV prefix.
        var agentDBSchemaSection: String?
        var sandboxStateSection: String?

        // ── Statics ──────────────────────────────────────────────────

        // SOUL: agent-authored identity layer for sandbox mode. Sits
        // between the user-authored persona (above) and operational
        // directives (below) so render order reinforces the inline
        // "earlier sections take precedence" framing — persona wins on
        // conflict. Sandbox-only by design: folder-mode agents are
        // short-lived and project-bound. `composer.append` drops empty
        // sections, so we don't re-check past the `nil` gate.
        if let soulSection {
            composer.append(
                .static(
                    id: "soul",
                    label: "Soul",
                    content: SystemPromptTemplates.soulSection(soulSection)
                )
            )
        }

        // Self-improvement: capture reusable work (scripts, clients, plugins)
        // and durable cross-session patterns (SOUL.md) so later sessions reuse
        // them instead of re-deriving. Sandbox-only — it references workspace
        // persistence, sandbox plugins, and SOUL.md, none of which exist
        // outside sandbox mode. The plugin-build bullets drop out when the
        // agent can't create plugins so the section spends no context on an
        // unavailable path. Sits right after SOUL so the two identity/learning
        // layers read together. Session-constant inputs keep it static.
        if !effectiveToolsOff, executionMode.usesSandboxTools {
            composer.append(
                .static(
                    id: "selfImprovement",
                    label: L("Self-Improvement"),
                    content: SystemPromptTemplates.selfImprovementGuidance(
                        canCreatePlugins: snapshot.canCreatePlugins,
                        compact: toolset.prefersCompactPrompt,
                        hostWritableCombined: executionMode.allowsHostWriteTools
                    )
                )
            )
        }

        // Agent DB onboarding (spec §5.5.3). Gated on `dbEnabled`; rendered
        // before model-family guidance so it sits as close to the persona as
        // possible (the agent should read it before any operational
        // guidance). The onboarding framing is session-constant, so it stays
        // STATIC.
        //
        // The schema snapshot (§5.5.5) is mid-session-mutable — the agent
        // creates/alters tables as it works — so it is captured here but
        // emitted as the DYNAMIC `agentDBSchema` section below, keeping the
        // cached prefix byte-stable across turns. The snapshot read can fail
        // when the DB couldn't open (rare); fall back to the "no tables yet"
        // empty state so the prompt is well-formed even when state is
        // partially broken.
        if !effectiveToolsOff, snapshot.dbEnabled {
            composer.append(
                .static(
                    id: "agentDB",
                    label: L("Agent DB"),
                    content: OnboardingPrompt.block
                )
            )
            let snapshotText = Self.renderSchemaSnapshot(
                agentId: agentId,
                allowOpen: allowBlockingDBOpen
            )
            if !snapshotText.isEmpty {
                agentDBSchemaSection = snapshotText
            }
        }

        // Per-model-family nudge — small, targeted blocks for known model
        // weaknesses (Gemma over-enumerates, GPT under-acts, LFM2/other
        // hedge and refuse without an obedience counterweight). Every
        // family now resolves to a block, including a deliberately minimal
        // default for unrecognised families; the blocks stay short so this
        // is not the bloated universal "agentic workflow" addendum we avoid.
        // `.small` windows get the compact variant where one exists — the
        // size class is session-constant, so the choice is KV-cache safe.
        // See ModelFamilyGuidance.swift.
        if !effectiveToolsOff,
            let familyGuidance = ModelFamilyGuidance.guidance(
                forModelId: snapshot.model,
                modelType: snapshot.modelType,
                compact: toolset.prefersCompactPrompt,
                workspaceTools: !resolvedNames.isDisjoint(with: ToolRegistry.coreWorkspaceToolNames)
            )
        {
            composer.append(
                .static(
                    id: "modelFamilyGuidance",
                    label: L("Model Family Guidance"),
                    content: familyGuidance
                )
            )
        }

        // Grounding: a short anti-fabrication rule for any tool-enabled
        // chat. Gated on tools being present (off-case is handled by the
        // persona's "answer from your own knowledge" clause) — both the
        // tools-off flag and the resolved schema are session-constant, so
        // this stays KV-cache safe. The full variant names
        // `capabilities_discover` / the Enabled capabilities list, so it is
        // only emitted when that tool is actually in the schema; otherwise
        // the tool-name-free base variant avoids the recitation-loop trap
        // `defaultPersona` documents.
        if !effectiveToolsOff, !resolvedNames.isEmpty {
            composer.append(
                .static(
                    id: "grounding",
                    label: L("Grounding"),
                    content: SystemPromptTemplates.groundingDirective(
                        discoveryAvailable: resolvedNames.contains("capabilities_discover"),
                        compact: toolset.prefersCompactPrompt
                    )
                )
            )
        }

        // Code style + risk-aware actions — general engineering discipline
        // for any agent that can mutate the user's filesystem or run
        // arbitrary code. Sandbox tools, folder tools, and any future
        // plugin tool that writes all qualify. The set lives at the top
        // of the file so it can grow as new mutation-capable tools land.
        if !effectiveToolsOff,
            !resolvedNames.isDisjoint(with: Self.codeEditToolNames)
        {
            composer.append(
                .static(
                    id: "codeStyle",
                    label: L("Code Style"),
                    content: toolset.prefersCompactPrompt
                        ? SystemPromptTemplates.codeStyleGuidanceCompact
                        : SystemPromptTemplates.codeStyleGuidance
                )
            )
        }
        if !effectiveToolsOff,
            !resolvedNames.isDisjoint(with: Self.mutationToolNames)
        {
            composer.append(
                .static(
                    id: "riskAware",
                    label: L("Risk-Aware Actions"),
                    content: toolset.prefersCompactPrompt
                        ? SystemPromptTemplates.riskAwareGuidanceCompact
                        : SystemPromptTemplates.riskAwareGuidance
                )
            )
        }
        appendUntrustedContentSection(
            composer: &composer, effectiveToolsOff: effectiveToolsOff, resolvedNames: resolvedNames)

        // Secret handling: route secret collection through the out-of-band
        // `sandbox_secret_set` prompt instead of chat (which is persisted to
        // the transcript), and keep secret values out of files, tool args, and
        // notes. Sandbox-only — it leans on the sandbox secret tools and the
        // env-var exposure that only exists in sandbox mode. Sits next to
        // Risk-aware so the two safety blocks read together. Session-constant.
        if !effectiveToolsOff, executionMode.usesSandboxTools {
            composer.append(
                .static(
                    id: "secretHandling",
                    label: L("Secret Handling"),
                    content: toolset.prefersCompactPrompt
                        ? SystemPromptTemplates.secretHandlingGuidanceCompact
                        : SystemPromptTemplates.secretHandlingGuidance
                )
            )
        }

        // Subagent capability guidance (Computer Use, Image Generation): one
        // registry-driven loop instead of parallel hand-written blocks. Each
        // capability's guidance is rendered only when its PRIMARY tool actually
        // resolved into the schema — the authoritative per-agent gate already
        // ran in `resolveTools`, so a section can never advertise a subagent
        // the model can't invoke. Schema-gated like codeStyle / riskAware /
        // agentLoopGuidance, so it stays session-constant + KV-cache stable,
        // and the registry's stable order keeps the rendered byte sequence
        // fixed (computerUse before imageGeneration, as before).
        if !effectiveToolsOff {
            // When `image` resolved but no ready edit model is installed, the
            // schema is the generation-only variant (see `resolveTools`), so
            // pick the matching generation-only guidance — the prompt must never
            // claim an edit the runtime can't perform. Read off the same warmed
            // cache the schema gate used (this is @MainActor).
            let hasReadyImageEditModel = ModelPickerItemCache.shared.hasReadyImageEditModel
            for capability in SubagentCapabilityRegistry.all {
                guard let sectionId = capability.guidanceSectionId,
                    let labelKey = capability.guidanceLabelKey,
                    resolvedNames.contains(capability.primaryToolName)
                else { continue }
                let imageGenerationOnly =
                    capability.id == SubagentCapabilityRegistry.image.id
                    && !hasReadyImageEditModel
                let fullGuidance =
                    imageGenerationOnly
                    ? SystemPromptTemplates.imageGenerationOnlyGuidance
                    : capability.guidance
                guard let fullGuidance else { continue }
                let compactGuidance =
                    imageGenerationOnly
                    ? SystemPromptTemplates.imageGenerationOnlyGuidanceCompact
                    : capability.guidanceCompact
                let guidance =
                    toolset.prefersCompactPrompt
                    ? (compactGuidance ?? fullGuidance)
                    : fullGuidance
                composer.append(
                    .static(
                        id: sectionId,
                        label: String(
                            localized: String.LocalizationValue(labelKey),
                            bundle: .module
                        ),
                        content: guidance
                    )
                )
            }
        }

        // Knowledge grant manifest: schema-gated like `spawn` above. The
        // retrieval tools resolving into the schema is not enough affordance
        // on its own — their descriptions don't say what the granted corpora
        // contain, so a small model never connects a domain question to
        // `search_knowledge` and answers from thin air. Enumerating the
        // ACTUAL grants (name + summary, captured on `snapshot`) makes the
        // collection's own description the trigger. Static: the grant set is
        // session-constant; a grant or summary edit re-renders it (a
        // one-time cached-prefix bust, like the other config-driven
        // sections).
        if !effectiveToolsOff,
            !resolvedNames.isDisjoint(with: Self.knowledgeToolNames),
            !snapshot.knowledgeCollections.isEmpty
        {
            composer.append(
                .static(
                    id: "knowledge",
                    label: L("Knowledge"),
                    content: SystemPromptTemplates.knowledgeGuidance(
                        collections: snapshot.knowledgeCollections
                    )
                )
            )
        }

        // Apple apps guidance: rendered only when an enabled app's tool
        // actually resolved into the schema (custom agents only — the
        // Default agent never carries Apple tools). Lists the enabled apps
        // so a change to the Abilities toggles re-renders the block.
        if !effectiveToolsOff {
            let resolvedApps = AppleApp.allCases.filter {
                !resolvedNames.isDisjoint(with: $0.toolNames)
            }
            if !resolvedApps.isEmpty {
                composer.append(
                    .static(
                        id: "appleApps",
                        label: L("Apple Apps"),
                        content: SystemPromptTemplates.appleAppsGuidance(apps: resolvedApps)
                    )
                )
            }
        }

        // Agent-loop guidance: short cheat-sheet for the chat-layer-
        // intercepted tools (todo / complete / clarify / share_artifact).
        // Always rendered when any loop tool resolves into the schema:
        // gating it on prior loop use (the old behaviour) meant the model
        // never saw the "when to call which" guide on its FIRST multi-step
        // task — exactly when it decides whether to keep a todo list at
        // all — and the section appearing mid-session busted the cached
        // prefix once. Schema-gated, so it is session-constant and
        // KV-cache stable. `.tiny` never reaches here (tools off).
        if !effectiveToolsOff,
            !resolvedNames.isDisjoint(with: Self.agentLoopToolNames)
        {
            composer.append(
                .static(
                    id: "agentLoopGuidance",
                    label: L("Agent Loop"),
                    content: SystemPromptTemplates.agentLoopGuidance(
                        compact: toolset.prefersCompactPrompt,
                        toolNames: resolvedNames
                    )
                )
            )
        }

        // Mode-specific capability framing: sandbox section when sandbox
        // tools are active, working-directory framing when chat is mounted
        // on a host folder. Static so it joins the cached prefix.
        //
        // Suppressed when tools are off (`effectiveToolsOff`): with no tool
        // schemas in the request, the dispatch tables describe tools the
        // model can't call (a hallucination invite) and — for tiny-context
        // models, the dominant always-on block — bury the user's turn in a
        // ~4K window. `effectiveToolsOff` is session-constant (agent toggle
        // OR size class), so this gate is KV-cache safe.
        if !effectiveToolsOff, executionMode.usesSandboxTools {
            // Derived identically to how the sandbox tools register their
            // home (`SandboxToolRegistrar` -> `BuiltinSandboxTools.register`)
            // so the prompt names the exact path `cwd` validation accepts.
            let sandboxHome = OsaurusPaths.inContainerAgentHome(
                SandboxAgentProvisioner.linuxName(for: agentId.uuidString)
            )
            composer.append(
                .static(
                    id: "sandbox",
                    label: L("Chat Sandbox"),
                    content: SystemPromptTemplates.sandbox(
                        home: sandboxHome,
                        hostReadCombined: executionMode.hostReadContext != nil,
                        hostWritable: executionMode.allowsHostWriteTools,
                        backgroundEnabled: snapshot.autonomousConfig?.backgroundProcessEnabled ?? false,
                        compact: toolset.prefersCompactPrompt
                    )
                )
            )
            // Mid-session-mutable: installed packages + configured secrets.
            // Captured here but emitted as the DYNAMIC `sandboxState` section
            // below so a `sandbox_install` or new secret stays fresh without
            // rewriting the cached prefix. `""` when nothing is recorded.
            let secretNames = CredentialResolver.availableKeys(agentId: agentId)
            let installedPackages = SandboxPackageManifest.shared.installed(
                agentId: agentId.uuidString
            )
            let state = SystemPromptTemplates.sandboxState(
                secretNames: secretNames,
                installedPackages: installedPackages
            )
            if !state.isEmpty {
                sandboxStateSection = state
            }
            // Legacy combined mode (a host workspace riding alongside the
            // sandbox). `resolveExecutionMode` never produces a host-read
            // context any more, so this branch is inert; kept for callers
            // that still construct the mode directly. Append the workspace
            // section + the `## Files`
            // path-routing block AFTER the sandbox section so the agent
            // reads sandbox framing first, then learns the workspace is a
            // separate filesystem. Static so it joins the cached prefix.
            if let hostRead = executionMode.hostReadContext {
                let writable = executionMode.allowsHostWriteTools
                composer.append(
                    .static(
                        id: "combinedHostRead",
                        label: writable ? L("Host Workspace") : L("Host Workspace (read-only)"),
                        content: SystemPromptTemplates.combinedHostRead(
                            from: hostRead,
                            allowSecretReads: false,
                            writable: writable
                        )
                    )
                )
            }
        } else if !effectiveToolsOff, let folder = executionMode.folderContext {
            composer.append(
                .static(
                    id: "folderContext",
                    label: L("Working Directory"),
                    content: SystemPromptTemplates.folderContext(
                        from: folder,
                        toolNames: baselineNames,
                        forceCodeOnly: forceCodeOnlyWorkspace
                    )
                )
            )
            // Bulk-edit steering: constant text, `.static` so it joins the
            // cached KV prefix (one-time cold prefill on update, byte-stable
            // per turn thereafter). Omitted on code-only workspaces unless
            // redaction tools are opted in.
            if !(folder.isCodeOnlyWorkspace || forceCodeOnlyWorkspace) || baselineNames.contains("redact_file") {
                composer.append(
                    .static(
                        id: "bulkEditGuidance",
                        label: L("Bulk Edits"),
                        content: SystemPromptTemplates.bulkEditGuidance()
                    )
                )
            }
        }

        // Capability-discovery nudge: explain how to recover when the
        // current tool kit is incomplete. The gate follows the actual
        // schema, not the mode label: manual-mode agents still carry
        // `capabilities_discover` / `capabilities_load` as pragmatic
        // always-loaded tools.
        //
        // KV-cache stability: capability prompt sections are determined only
        // by the resolved static schema, never by query wording.
        if toolset.capabilityPromptSectionsEnabled,
            !effectiveToolsOff,
            tools.contains(where: { $0.function.name == "capabilities_discover" })
        {
            // Sandbox mode needs its explicit build/escalation ladder.
            // Verbose non-sandbox prompts retain the discover/load tutorial.
            // Compact non-sandbox prompts already carry the complete contract
            // in compact Grounding + the discovery/load tool schemas, so a
            // second prose section would only repeat those instructions.
            let nudge: String?
            if executionMode.usesSandboxTools {
                nudge = SystemPromptTemplates.capabilityDiscoveryNudgeSandbox(
                    canCreatePlugins: snapshot.canCreatePlugins,
                    compact: toolset.prefersCompactPrompt
                )
            } else {
                nudge =
                    toolset.prefersCompactPrompt
                    ? nil
                    : SystemPromptTemplates.capabilityDiscoveryNudge
            }
            if let nudge {
                composer.append(
                    .static(
                        id: "capabilityNudge",
                        label: L("Capability Discovery"),
                        content: nudge
                    )
                )
            }
        }

        // Enabled capabilities manifest: the grounded answer for loadable
        // dynamic tools and skills. The schema only carries a fixed hot subset;
        // without this block a small model looks at its schema, sees nothing,
        // and denies a capability that is actually enabled. Always-injected
        // gated built-ins are grounded by their live schema/guidance instead;
        // listing them here would falsely imply capabilities_load can bypass
        // their per-agent gates. We inject every loadable tool + plugin skill
        // grouped by plugin, plus a trailing standalone-skills group, so
        // tools AND skills) are answerable from grounded context with zero
        // tool calls. This is the single grounded enumeration: it subsumes
        // the old "Plugin Companions" and "Skill Suggestions" sections.
        //
        // The string is rendered+frozen in `resolveEnabledManifest` and
        // injected as a STATIC section so it joins the cached KV prefix and
        // stays byte-stable across turns — the manifest no longer shrinks as
        // the agent loads tools. Verbose manifests receive the companion
        // `skillsGovern` block only when a plugin actually contains both a
        // skill and tools; compact manifests already encode that workflow in
        // their single `plugin/<id> — skill-governed` load action.
        if let manifestSection = toolset.enabledManifest, !manifestSection.isEmpty {
            composer.append(
                .static(
                    id: "enabledManifest",
                    label: L("Enabled Capabilities"),
                    content: manifestSection
                )
            )
            if SystemPromptTemplates.enabledManifestNeedsSkillGovernance(
                manifestSection,
                compact: toolset.prefersCompactPrompt
            ) {
                composer.append(
                    .static(
                        id: "skillsGovern",
                        label: L("Skills that govern tool groups"),
                        content: SystemPromptTemplates.skillsGovernToolGroups(
                            names: Self.capabilityToolNames(inSchema: resolvedNames) ?? .legacy
                        )
                    )
                )
            }
        }

        appendPluginCreatorSection(
            composer: &composer,
            snapshot: snapshot,
            effectiveToolsOff: effectiveToolsOff,
            executionMode: executionMode,
            prefersCompactPrompt: toolset.prefersCompactPrompt,
            trace: trace
        )

        // ── Dynamics ─────────────────────────────────────────────────

        // Agent DB schema snapshot + live sandbox state (installed packages
        // / configured secrets). Both derive from mid-session-mutable state,
        // so they sit AFTER the static prefix break: they update freely turn
        // to turn (the model always sees current state) without invalidating
        // the cached KV prefix. The framing for each lives in its static
        // counterpart above (`agentDB` / `sandbox`).
        if let agentDBSchemaSection {
            composer.append(
                .dynamic(
                    id: "agentDBSchema",
                    label: L("Agent DB Schema"),
                    content: agentDBSchemaSection
                )
            )
        }
        if let sandboxStateSection {
            composer.append(
                .dynamic(
                    id: "sandboxState",
                    label: L("Sandbox State"),
                    content: sandboxStateSection
                )
            )
        }

        appendSandboxUnavailableNotice(
            composer: &composer,
            snapshot: snapshot,
            agentId: agentId,
            executionMode: executionMode,
            trace: trace
        )

        // Channel destinations: the redacted list of operator-approved
        // proactive publish routes for THIS agent and THIS run source.
        // Dynamic on purpose — destination settings are mid-session-mutable
        // (mode/rate/guidance edits, new bindings), so the section re-reads
        // the store each turn without rewriting the cached static prefix.
        // Gated on the publish tool actually being in the schema so the
        // prompt never advertises a capability the model can't invoke.
        if let channelDestinationsSection {
            composer.append(
                .dynamic(
                    id: "channelDestinations",
                    label: L("Where It Can Post"),
                    content: channelDestinationsSection
                )
            )
        }
    }

    /// True when any Agent Channel surface is configured: an enabled custom
    /// JSON connection, a native provider (Discord/Slack/Telegram/iMessage)
    /// with configured rooms, or any outbound destination binding. The old
    /// check only saw enabled CUSTOM connections, so agents using only the
    /// native providers never got the `agent_channel_*` family into their
    /// enabled manifest.
    @MainActor
    static func hasAnyConfiguredAgentChannel(
        configuration: AgentChannelConfiguration
    ) -> Bool {
        if configuration.connections.contains(where: \.enabled) { return true }
        if !configuration.bindings.isEmpty { return true }
        let discord = DiscordConnectionService.shared.configuration()
        if !discord.readableChannelIds.isEmpty || !discord.writableChannelIds.isEmpty {
            return true
        }
        let slack = SlackConnectionService.shared.configuration()
        if !slack.readableChannelIds.isEmpty || !slack.writableChannelIds.isEmpty
            || !SlackConnectionConfigurationStore.accountConnectionIds().isEmpty
        {
            return true
        }
        if !ChannelAccounts.accounts(kind: .discord).filter({ !$0.isPrimary }).isEmpty
            || !ChannelAccounts.accounts(kind: .telegram).filter({ !$0.isPrimary }).isEmpty
        {
            return true
        }
        let telegram = TelegramConnectionService.shared.configuration()
        if !telegram.readableChatIds.isEmpty || !telegram.writableChatIds.isEmpty {
            return true
        }
        let imessage = IMessageConnectionService.shared.configuration()
        if !imessage.readableChatIds.isEmpty || !imessage.writableChatIds.isEmpty {
            return true
        }
        let whatsapp = WhatsAppConnectionService.shared.configuration()
        if !whatsapp.readableChatIds.isEmpty || !whatsapp.writableChatIds.isEmpty {
            return true
        }
        if !EmailChannelService.shared.configuration().accounts.isEmpty {
            return true
        }
        return false
    }

    /// Render the redacted, deterministic "Where It Can Post" section for
    /// one agent + run source. Lists ONLY this agent's usable bindings that
    /// allow the current run source — stable binding ids, labels,
    /// connection/room display ids, outbound mode, and operator guidance.
    /// Never secrets, credentials, sender identities, or another agent's
    /// destinations. Returns nil when nothing is publishable from this run
    /// (including unmappable/absent sources — plugin, HTTP, and inbound
    /// channel runs must not be told they can publish).
    static func channelDestinationsSection(
        bindings: [AgentChannelBinding],
        source: SessionSource?
    ) -> String? {
        guard let source,
            let runSource = AgentChannelBindingRunSource(sessionSource: source)
        else { return nil }
        let visible =
            bindings
            .filter { $0.isUsable && $0.allows(source: runSource) }
            .sorted { $0.id < $1.id }
        guard !visible.isEmpty else { return nil }

        var lines: [String] = []
        lines.append(
            "You may proactively publish messages to these operator-approved destinations "
                + "with the `agent_channel_publish` tool. Reference destinations ONLY by "
                + "`binding_id`; never invent destinations or raw room ids. Use a stable "
                + "`intent_key` per logical message so retries never double-send."
        )
        lines.append("")
        for binding in visible {
            let modeNote: String
            switch binding.outboundMode {
            case .off:
                continue
            case .draft:
                modeNote = "records a local draft for the operator; nothing is sent"
            case .confirm:
                modeNote = "requires operator confirmation before sending"
            case .autonomous:
                modeNote = "sends directly (host-enforced rate limits apply)"
            }
            var row =
                "- binding_id: `\(binding.id)` — \(binding.displayLabel) "
                + "(\(binding.connectionId) room \(binding.roomId)"
            if let threadId = binding.threadId, !threadId.isEmpty {
                row += ", thread \(threadId)"
            }
            row += "; mode: \(binding.outboundMode.rawValue) — \(modeNote))"
            lines.append(row)
            if !binding.guidance.isEmpty {
                lines.append("  When to use: \(binding.guidance)")
            }
        }
        lines.append("")
        lines.append(
            "Only publish when the destination's \"when to use\" guidance applies. "
                + "A `queued_for_approval`, `draft_recorded`, or `delivery_unknown` result "
                + "is final for this run — do not retry it. An optional `thread_id` may "
                + "target a thread inside the destination's room only when the destination "
                + "does not already pin a thread."
        )
        return lines.joined(separator: "\n")
    }

    /// Build the complete **loadable** enabled-capabilities manifest: every
    /// enabled dynamic tool plus every installed skill, regardless of what
    /// landed in this turn's hot schema. Authoritatively gated built-ins
    /// (Browser Use, Computer Use, Image, Spawn, and per-agent
    /// abilities) are injected directly when effective and are deliberately
    /// absent here: `capabilities_load` cannot bypass their owning flags.
    ///
    /// This is a static enumeration, not a per-turn delta. Under Design C the
    /// rendered string is frozen at session start and injected as a static
    /// prefix section, so it must NOT depend on the loaded tool subset or the
    /// user query — both of those vary per turn and would bust the prefix
    /// KV-cache. The model reaches every listed capability via
    /// `capabilities_load`; the manifest is purely the grounded answer to
    /// "do you have X".
    ///
    /// Contents:
    /// - **Tools**: all enabled loadable dynamic tools, grouped by plugin.
    /// - **Plugin skills**: installed skills carrying a `pluginId`, in their
    ///   plugin group (skills never enter the tool schema, so they are what
    ///   the "Skills that govern tool groups" rule binds to).
    /// - **Standalone skills**: installed skills with no `pluginId`, enumerated
    ///   directly from `SkillManager` into a trailing "Skills (no plugin)"
    ///   group — no embedding search, no query ranking.
    ///
    /// Order is deterministic for byte-stable rendering: plugin groups sorted
    /// by stable group id, tools alphabetical within a group, skills by
    /// `skillRecency` (last use by this agent) then name, and the standalone
    /// group always last. The prompt passes the agent's usage once, when the
    /// manifest freezes.
    @MainActor
    /// Internal (not private): `capabilities_discover`'s exact paginated
    /// `list: "enabled"` mode reuses this derivation so its listing and the
    /// prompt manifest can never disagree about what is enabled.
    static func deriveEnabledManifest(
        agentId: UUID,
        includeAgentChannelTools: Bool = true,
        skillRecency: [UUID: Date] = [:]
    ) -> [SystemPromptTemplates.ManifestPluginGroup] {
        let allowedTools = AgentManager.shared.effectiveEnabledToolNames(for: agentId).map(Set.init)

        // Tools: live dynamic catalog is already enabled-filtered; intersect
        // with the agent allowlist (nil = legacy global). The complete set —
        // no enabled-minus-loaded subtraction, so the manifest stays constant
        // as the agent loads tools mid-session.
        var toolsByGroup: [String: [SystemPromptTemplates.ManifestCapability]] = [:]
        var ungroupedTools: [SystemPromptTemplates.ManifestCapability] = []
        let hasEnabledAgentChannel =
            includeAgentChannelTools
            && Self.hasAnyConfiguredAgentChannel(
                configuration: AgentChannelConfigurationStore.load()
            )
        for entry in ToolRegistry.shared.listDynamicTools() {
            guard allowedTools?.contains(entry.name) ?? true,
                hasEnabledAgentChannel
                    || !ToolRegistry.agentChannelToolNames.contains(entry.name)
            else { continue }
            let capability = SystemPromptTemplates.ManifestCapability(
                name: entry.name,
                description: entry.description
            )
            if let group = ToolRegistry.shared.groupName(for: entry.name), !group.isEmpty {
                toolsByGroup[group, default: []].append(capability)
            } else if allowedTools != nil,
                ToolRegistry.shared.manifestsIndividually(entry.name)
            {
                // A small set of intentional ungrouped fixtures expose their
                // exact tool id rather than a nonexistent `plugin/<id>` alias.
                // Ordinary anonymous registry entries remain omitted.
                ungroupedTools.append(capability)
            }
        }

        // Plugin skills (pluginId != nil), plus standalone skills
        // (pluginId == nil) collected for the trailing synthetic group, both
        // straight from `SkillManager` — no search. An agent with a skill
        // allow-list sees only the skills on it.
        var skillsByGroup: [String: [SystemPromptTemplates.ManifestCapability]] = [:]
        var standaloneCaps: [SystemPromptTemplates.ManifestCapability] = []
        var skillLastUsed: [String: Date] = [:]
        let skillOwner = AgentManager.shared.agent(for: agentId)
        let scopedSkills = SkillManager.shared.skills.filter { skillOwner?.allowsSkill($0) ?? true }
        // Same-named skills get exact qualified names so each advertised
        // `skill/<name>` loads the skill it describes.
        let skillNames = SkillScope.capabilityNames(for: scopedSkills)
        for skill in scopedSkills {
            let cap = SystemPromptTemplates.ManifestCapability(
                name: skillNames[skill.id] ?? skill.name,
                description: skill.description
            )
            if let date = skillRecency[skill.id] { skillLastUsed[cap.name] = date }
            if let pluginId = skill.pluginId, !pluginId.isEmpty {
                skillsByGroup[pluginId, default: []].append(cap)
            } else {
                standaloneCaps.append(cap)
            }
        }
        // This agent's recently used skills first, so the capped list keeps
        // them; the rest alphabetical.
        func bySkillUse(
            _ a: SystemPromptTemplates.ManifestCapability,
            _ b: SystemPromptTemplates.ManifestCapability
        ) -> Bool {
            switch (skillLastUsed[a.name], skillLastUsed[b.name]) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.name < b.name
            }
        }

        // Deterministic order: group ids alphabetical, tools alphabetical
        // within a group, skills by this agent's recent use then name.
        let allGroupIds = Set(toolsByGroup.keys).union(skillsByGroup.keys)
        let orderedIds = allGroupIds.sorted()
        var groups = orderedIds.map { groupId in
            SystemPromptTemplates.ManifestPluginGroup(
                groupId: groupId,
                pluginDisplay: pluginDisplayName(for: groupId),
                skills: (skillsByGroup[groupId] ?? []).sorted(by: bySkillUse),
                tools: (toolsByGroup[groupId] ?? []).sorted { $0.name < $1.name }
            )
        }

        if !ungroupedTools.isEmpty {
            groups.append(
                SystemPromptTemplates.ManifestPluginGroup(
                    pluginDisplay: "Other enabled tools",
                    skills: [],
                    tools: ungroupedTools.sorted { $0.name < $1.name }
                )
            )
        }

        // Trailing synthetic group for standalone (non-plugin) skills,
        // alphabetical for byte-stable rendering.
        if !standaloneCaps.isEmpty {
            groups.append(
                SystemPromptTemplates.ManifestPluginGroup(
                    pluginDisplay: "Skills (no plugin)",
                    skills: standaloneCaps.sorted(by: bySkillUse),
                    tools: []
                )
            )
        }
        return groups
    }

    /// Friendly plugin name for the manifest. Native plugins carry a
    /// `name` in their manifest; MCP / sandbox-plugin groups don't, so we
    /// fall back to the raw group id. Production prompt entry points wait for
    /// `PluginManager.ensurePromptCatalogReady()` before reaching here, so
    /// launch scheduling cannot alternate between the two representations.
    @MainActor
    private static func pluginDisplayName(for pluginId: String) -> String {
        if let loaded = PluginManager.shared.loadedPlugin(for: pluginId),
            let display = loaded.plugin.manifest.name,
            !display.isEmpty
        {
            return display
        }
        return pluginId
    }

    /// Tools that drive the chat-layer agent loop — `agentLoopGuidance`
    /// fires when any one of these resolves into the schema.
    static let agentLoopToolNames: Set<String> = [
        "todo", "complete", "clarify", "share_artifact",
    ]

    /// The Default agent's routing / escape-hatch write tool — used to create
    /// or activate another agent for out-of-scope asks (via a small
    /// declarative apply). Kept loaded even when other configure writes would
    /// be deferred on small local models, because the out-of-scope handoff is
    /// a core, frequent path that shouldn't pay a `capabilities_load`
    /// round-trip first. Since the declarative consolidation this is also the
    /// ONLY configure write tool.
    static let defaultAgentRoutingToolName = "osaurus_config"

    /// Tools that keep their full schema in the first-turn bootstrap. They
    /// are the path for discovering and upgrading every other capability, so
    /// their argument contracts must stay explicit even while the rest of the
    /// always-loaded surface ships as a compact schema skeleton.
    /// `capabilities` was missing from this list from the day the unified
    /// gateway replaced the legacy pair: custom agents saw it skeletonized to
    /// "Search for or load optional capabilities." with the `ids`/`query`
    /// property prose stripped — including the load-bearing "IDs are values,
    /// never callable function names" rule.
    private static let fullBootstrapToolNames: Set<String> = [
        "capabilities", "capabilities_discover", "capabilities_load",
    ]

    /// Loop tools whose ARGUMENT constraints must survive the bootstrap:
    /// the ≥30-char `summary` rule (`complete`), the option limits
    /// (`clarify`), and the path-vs-content rules (`share_artifact`) all
    /// live in property descriptions the plain skeleton strips — and these
    /// tools are typically called without a prior `capabilities_load` that
    /// would restore the full spec. Middle tier: one-line description +
    /// full parameter schema, so small models see the constraints on turn 1
    /// without paying for the full prose (which the `.small` budget
    /// guardrail can't afford).
    ///
    /// The knowledge write tools qualify on the same grounds, and the cost of
    /// leaving them out was measured rather than guessed. With their property
    /// descriptions stripped, a live model sent `documents` as a prose STRING
    /// instead of an array, and — because the rule "when replacing a
    /// document, carry its `---` frontmatter across, `read_knowledge` returns
    /// the body without it" lives in the `content` description — replaced
    /// documents kept losing their title, type and tags. Both are argument
    /// contracts, both were invisible, and neither tool is ever reached via a
    /// `capabilities_load` that would have restored the full spec.
    ///
    /// The Architect's tools qualify too: the op shapes `workflow_draft`
    /// accepts and the `trigger` `workflow_propose_save` takes are described
    /// only in their properties, and the Architect has no `capabilities_load`.
    /// Skeletonized, a local model spent its whole turn guessing the `ops`
    /// format instead of building the draft.
    private static let constraintPreservingBootstrapToolNames: Set<String> = Set([
        "complete", "clarify", "share_artifact",
        // Small schemas whose property descriptions carry the syntax: the
        // checklist line format and the recall query shape.
        "todo", "search_memory",
        "write_knowledge", "delete_knowledge", "edit_knowledge",
        // The `reason` property description is the only place the model
        // learns the argument is a user-facing sentence shown in the picker.
        PromptWorkingFolderTool.toolName,
    ]).union(ToolRegistry.architectToolNames)

    /// Compress first-turn always-loaded specs by keeping the callable name,
    /// a one-line description, and the JSON shape without verbose property
    /// descriptions. Full schemas still enter via manual picks or
    /// `capabilities_load`; this only shrinks the baseline every chat pays
    /// before the user has asked for a concrete capability.
    /// Internal (not private) so the bootstrap-compaction invariants can be
    /// unit-tested directly without standing up the full tool registry.
    static func compactBootstrapSpec(_ tool: Tool) -> Tool {
        guard !fullBootstrapToolNames.contains(tool.function.name), !RunWorkflowTool.isDelegationSpec(tool)
        else { return tool }
        return forcedCompactBootstrapSpec(tool)
    }

    /// Apply the bootstrap skeleton unconditionally — even to a tool normally
    /// kept at full spec by `fullBootstrapToolNames`.
    /// `constraintPreservingBootstrapToolNames` still keep their full
    /// parameter schema (only the prose description is trimmed).
    static func forcedCompactBootstrapSpec(_ tool: Tool) -> Tool {
        // A custom agent's hand-off schema is already one line, and its
        // agent names and `task` contract are the schema.
        if RunWorkflowTool.isDelegationSpec(tool) { return tool }
        let name = tool.function.name
        let description = oneLineToolDescription(tool.function.description)
        if constraintPreservingBootstrapToolNames.contains(name) {
            return Tool(
                type: tool.type,
                function: ToolFunction(
                    name: name,
                    description: description,
                    parameters: tool.function.parameters
                )
            )
        }
        return Tool(
            type: tool.type,
            function: ToolFunction(
                name: name,
                description: description,
                parameters: compactParameterSkeleton(tool.function.parameters)
            )
        )
    }

    /// Tool descriptions often carry examples and recovery prose that duplicate
    /// the full schema. The bootstrap keeps just the first sentence because
    /// the model only needs to decide whether to call or load the tool.
    ///
    /// A sentence ends only on `.`/`!`/`?` that is followed by whitespace or
    /// the end of the string, so periods inside paths (`~/.venv/`) or
    /// abbreviations (`e.g.`) don't truncate the description mid-token.
    /// Compaction is a pure function of the description string, but the
    /// per-character Unicode scans below run for every bootstrap tool on
    /// every fresh compose (including the preview compose inside a view-body
    /// evaluation), so identical inputs are memoized.
    nonisolated(unsafe) private static var oneLineDescriptionMemo: [String: String] = [:]
    private static let oneLineDescriptionMemoLock = NSLock()

    private static func oneLineToolDescription(_ description: String?) -> String? {
        guard let description else { return nil }
        oneLineDescriptionMemoLock.lock()
        let cached = oneLineDescriptionMemo[description]
        oneLineDescriptionMemoLock.unlock()
        if let cached { return cached.isEmpty ? nil : cached }
        let result = oneLineToolDescriptionImpl(description)
        oneLineDescriptionMemoLock.lock()
        oneLineDescriptionMemo[description] = result ?? ""
        oneLineDescriptionMemoLock.unlock()
        return result
    }

    private static func oneLineToolDescriptionImpl(_ description: String) -> String? {
        let collapsed =
            description
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }

        let chars = Array(collapsed)
        var sentenceEndOffset: Int?
        for i in chars.indices where ".!?".contains(chars[i]) {
            let isLast = i == chars.count - 1
            // A period only ends a sentence when it's followed by whitespace
            // or the end of the string. Periods inside a path (`~/.venv/`) are
            // followed by a non-space character, so they never match.
            guard isLast || chars[i + 1].isWhitespace else { continue }
            // Don't break on a trailing period that belongs to a common
            // abbreviation (`e.g.`, `i.e.`, `etc.`), which is mid-sentence.
            if chars[i] == ".", Self.endsWithAbbreviation(chars, at: i) { continue }
            sentenceEndOffset = i
            break
        }
        let firstSentence =
            sentenceEndOffset.map { String(chars[...$0]) } ?? collapsed
        if firstSentence.count <= 180 { return firstSentence }
        return String(firstSentence.prefix(177)) + "..."
    }

    /// Common abbreviations whose trailing period is not a sentence boundary.
    private static let descriptionAbbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "approx.", "incl.", "no.", "fig.",
    ]

    /// Returns true when the word ending at `index` (a `.`) is a known
    /// abbreviation, so the caller keeps scanning for the real sentence end.
    private static func endsWithAbbreviation(_ chars: [Character], at index: Int) -> Bool {
        var start = index
        while start > 0, !chars[start - 1].isWhitespace { start -= 1 }
        let word = String(chars[start ... index]).lowercased()
        return descriptionAbbreviations.contains(word)
    }

    /// Drop recursive `description` fields but preserve the schema's shape,
    /// required keys, enums, and object/array nesting. That keeps argument
    /// validation legible for small models while removing the prose that
    /// dominates the first-turn `tools[]` token cost.
    private static func compactParameterSkeleton(_ value: JSONValue?) -> JSONValue? {
        guard let value else { return nil }
        return compactSchema(value, keysArePropertyNames: false)
    }

    /// Recursive worker for `compactParameterSkeleton`. `keysArePropertyNames`
    /// is true when walking the children of a `"properties"` object — those
    /// keys are parameter NAMES (e.g. a parameter literally named
    /// `description`) and must be preserved. Elsewhere `"description"` is a
    /// JSON-Schema annotation and is dropped. Without this distinction the
    /// compaction silently deletes a `description` parameter while leaving it
    /// in `required`, producing an impossible schema (the `sandbox_secret_set`
    /// bug).
    private static func compactSchema(
        _ value: JSONValue,
        keysArePropertyNames: Bool
    ) -> JSONValue {
        switch value {
        case .object(let object):
            var compact: [String: JSONValue] = [:]
            for (key, nested) in object {
                if keysArePropertyNames {
                    // Parameter name: keep it, compact its schema.
                    compact[key] = compactSchema(nested, keysArePropertyNames: false)
                } else if key == "description" {
                    // Schema annotation prose: drop.
                    continue
                } else {
                    compact[key] = compactSchema(nested, keysArePropertyNames: key == "properties")
                }
            }
            return .object(compact)
        case .array(let array):
            return .array(array.map { compactSchema($0, keysArePropertyNames: false) })
        case .string, .number, .bool, .null:
            return value
        }
    }

    /// Tools belonging to the Agent DB feature (spec §6). Gated on
    /// `AgentConfigSnapshot.dbEnabled` in `resolveTools` so agents that
    /// haven't opted in don't see them in the schema or the system
    /// prompt — keeps tool count + token cost the same as before for
    /// users who never enable the feature.
    static let agentDBToolNames: Set<String> = [
        "db_schema", "db_create_table", "db_alter_table", "db_migrate",
        "db_insert", "db_upsert", "db_import", "db_export", "db_update", "db_delete", "db_restore",
        "db_query", "db_execute",
        // Saved views (spec §6.3 / phase 2).
        "db_define_view", "db_run_view", "db_list_views", "db_drop_view",
    ]

    /// Self-scheduling + notification tools. Registered as built-ins but
    /// gated on `AgentConfigSnapshot.selfSchedulingEnabled` (a dedicated
    /// per-agent opt-in, decoupled from the schedule-mode picker) in
    /// `resolveTools`, so an agent that hasn't enabled self-scheduling
    /// doesn't pay the schema/token cost for tools it won't use.
    static let schedulerToolNames: Set<String> = [
        "schedule_next_run", "cancel_next_run", "notify",
    ]

    /// Knowledge retrieval tools. Registered as built-ins but gated on
    /// `AgentConfigSnapshot.knowledgeEnabled` (per-agent opt-in, pre-folded
    /// with "has at least one granted collection") in `resolveTools`.
    /// Collection scoping is enforced again at execution time inside the
    /// tools, so this strip is a token-cost optimization, not the boundary.
    static let knowledgeToolNames: Set<String> = [
        "search_knowledge", "read_knowledge", "list_knowledge",
        "flag_knowledge_stale", "list_knowledge_tickets",
        // Direct write follows the collection grant, not a separate role: the
        // grant is the access boundary and the approval modal is the consent
        // gate. Gating it behind an extra opt-in is what left an agent with
        // knowledge grants unable to write and unable to say why (#2439).
        "write_knowledge", "delete_knowledge", "edit_knowledge",
        "update_knowledge_ticket",
    ]

    /// Formerly curator-only knowledge tools.
    ///
    /// Now EMPTY. `propose_knowledge_update` was removed with the proposal
    /// architecture, and `update_knowledge_ticket` moved to the ordinary
    /// knowledge set: claiming or releasing a ticket is bookkeeping over an
    /// annotation, never a corpus mutation, so it does not need a role of its
    /// own. Kept as an empty set rather than deleted so the composer's
    /// gate/strip pair keeps its shape for a future privileged group.
    static let knowledgeCuratorToolNames: Set<String> = []

    /// Render the schema snapshot block injected after the onboarding
    /// prompt when `dbEnabled` is true. Best-effort: a failure to open
    /// the DB (e.g. the user just enabled the toggle and the first
    /// open hasn't run yet) falls back to the empty-state block so the
    /// agent never sees a half-rendered prompt. Sync because the
    /// underlying `LocalAgentBridge.schemaSnapshot` is sync.
    /// `allowOpen: false` (the preview/budget path, which runs during
    /// SwiftUI body evaluation) reads only an already-open cached
    /// connection — a first open does file I/O plus SQLCipher key
    /// derivation and has hung the main thread for 3+ seconds.
    static func renderSchemaSnapshot(agentId: UUID, allowOpen: Bool = true) -> String {
        guard allowOpen else {
            return LocalAgentBridge.shared.schemaSnapshotIfOpen(agentId: agentId)
                ?? SchemaSnapshot.emptyStateBlock
        }
        do {
            return try LocalAgentBridge.shared.schemaSnapshot(agentId: agentId)
        } catch {
            debugLog(
                "[Context:agentDB] schema snapshot unavailable for "
                    + "\(agentId.uuidString): \(error.localizedDescription); "
                    + "falling back to empty state"
            )
            return SchemaSnapshot.emptyStateBlock
        }
    }

    /// Tools that can mutate the user's filesystem, exec arbitrary code,
    /// or install dependencies. `codeStyleGuidance` and `riskAwareGuidance`
    /// fire whenever any one of these resolves into the schema. Grow this
    /// set as new write-capable tools land (plugin tools, future sandbox
    /// tools, etc.).
    static let mutationToolNames: Set<String> = [
        // sandbox built-ins
        "sandbox_write_file", "sandbox_exec",
        "sandbox_install",
        // folder tools
        "file_write", "file_edit", "shell_run",
    ]

    private static func appendUntrustedContentSection(
        composer: inout SystemPromptComposer,
        effectiveToolsOff: Bool,
        resolvedNames: Set<String>
    ) {
        guard !effectiveToolsOff, !resolvedNames.isDisjoint(with: externalContentToolNames) else { return }
        composer.append(
            .static(
                id: "untrustedContent",
                label: L("Content You Read"),
                content: SystemPromptTemplates.untrustedContentGuidance
            )
        )
    }

    /// Tools whose results carry text someone other than the user wrote.
    /// `web_search` / `search_and_extract` are left out: they load in plain
    /// chat and mark their own results `web_content_untrusted`.
    static let externalContentToolNames: Set<String> = [
        "file_read", "file_search", "shell_run",
        "sandbox_read_file", "sandbox_exec",
        "mail_list", "mail_read", "mail_search", "mail_thread",
        "messages_conversations", "messages_read", "messages_search", "messages_unread",
    ]

    /// Subset of `mutationToolNames` that actually authors/edits files.
    /// `codeStyleGuidance` (an editing-discipline block) gates on this
    /// rather than the full mutation set so a chat that only has shell /
    /// install tools (e.g. "run this script") doesn't pay the code-style
    /// preamble. `riskAwareGuidance` keeps the broader `mutationToolNames`
    /// gate because destructive risk applies to exec/install too. Both
    /// gates are session-constant (driven by the frozen schema).
    static let codeEditToolNames: Set<String> = [
        "sandbox_write_file", "file_write", "file_edit",
    ]

    /// Capture the always-loaded names present in this turn's schema so
    /// callers can stash the snapshot for the next turn. When a snapshot
    /// was supplied, just echo it; otherwise compute fresh from the
    /// registry. The transient `sandbox_init_pending` placeholder is
    /// dropped from a fresh snapshot so it doesn't pin into future turns
    /// — see the `filterFrozen` carve-outs in `resolveTools` for why.
    /// Shared between `finalizeContext` and `composePreviewContext` so
    /// both paths produce the same `ComposedContext.alwaysLoadedNames`.
    @MainActor
    private static func resolveAlwaysLoadedNames(
        tools: [Tool],
        executionMode: ExecutionMode,
        frozenAlwaysLoadedNames: LoadedTools?
    ) -> LoadedTools {
        if let frozenAlwaysLoadedNames {
            return frozenAlwaysLoadedNames
        }
        let live = ToolRegistry.shared.alwaysLoadedSpecs(mode: executionMode)
            .map { $0.function.name }
        let resolved = Set(tools.map { $0.function.name })
        return Set(live)
            .intersection(resolved)
            .subtracting([BuiltinSandboxTools.initPendingToolName])
    }

    /// Synchronous preview compose for the welcome-screen Context Budget
    /// popover. Mirrors `composeChatContext` so the popover lists the same
    /// sections the next send will emit. Under Design C the schema is a fixed
    /// hot set and the enabled-capabilities manifest is query-independent, so
    /// there is no longer a per-turn preflight/skill-search delta to miss —
    /// the preview prices the static prefix exactly.
    ///
    /// Memory is out of scope (it's prepended to the user message, not the
    /// system prompt) — callers feed the per-turn estimate to
    /// `ContextBreakdown.from` separately, which surfaces the `Memory` row.
    @MainActor
    static func composePreviewContext(
        agentId: UUID,
        executionMode: ExecutionMode,
        model: String? = nil,
        modelType: String? = nil
    ) -> ComposedContext {
        // Same one-shot snapshot as the real send path so the popover
        // can never disagree with the next compose's gate decisions.
        let snapshot = AgentConfigSnapshot.capture(
            agentId: agentId,
            modelOverride: model,
            modelTypeOverride: modelType
        )
        return composePreviewContext(snapshot: snapshot, executionMode: executionMode)
    }

    /// Snapshot-taking variant of `composePreviewContext`. Lets the agent
    /// editor price a DRAFT capability state (local toggles that haven't
    /// gone through the debounced save yet) by constructing the snapshot
    /// itself instead of capturing the persisted one — while still running
    /// the exact section + tool gates the next real send would.
    @MainActor
    static func composePreviewContext(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode
    ) -> ComposedContext {
        let agentId = snapshot.agentId
        var composer = forChat(
            snapshot: snapshot,
            agentId: agentId,
            executionMode: executionMode
        )
        let toolset = previewToolset(snapshot: snapshot, executionMode: executionMode)
        reconcileOrchestratorAddendum(
            composer: &composer,
            snapshot: snapshot,
            executionMode: executionMode,
            toolset: toolset
        )
        // Sync soul read — the preview path is itself sync and the file
        // is tiny + local. `resolveSoul` is just an async wrapper around
        // `loadSoulContent` for trace marks, so calling the underlying
        // helper directly keeps the popover honest with no I/O hop.
        let soulSection: String? =
            executionMode.usesSandboxTools
            ? loadSoulContent(
                linuxName: SandboxAgentProvisioner.linuxName(for: agentId.uuidString),
                maxBytes: soulCap(forModel: snapshot.model)
            )
            : nil
        appendGatedSections(
            composer: &composer,
            snapshot: snapshot,
            toolset: toolset,
            agentId: agentId,
            executionMode: executionMode,
            soulSection: soulSection,
            allowBlockingDBOpen: false
        )
        composer.applyExperimentAblation()

        let manifest = composer.manifest()
        let rendered = composer.render()

        return ComposedContext(
            prompt: rendered,
            manifest: manifest,
            tools: toolset.tools,
            toolTokens: ToolRegistry.shared.totalEstimatedTokens(for: toolset.tools),
            memorySection: nil,
            alwaysLoadedNames: toolset.alwaysLoadedNames,
            initialToolSpecs: toolset.sessionBaselineTools,
            cacheHint: manifest.staticPrefixHash(tools: toolset.tools),
            staticPrefix: manifest.staticPrefixContent,
            contextDisable: toolset.contextDisable
        )
    }

    /// Sync companion to `resolveToolset` for the preview path. Always passes
    /// nil for the freeze snapshot — the popover prices what
    /// `composeChatContext(query: "")` would emit, not a mid-session
    /// freeze.
    ///
    /// Prompt and tool shape are query-independent, so pricing against `""`
    /// matches every send made with the same settings and execution mode.
    @MainActor
    private static func previewToolset(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode
    ) -> ResolvedToolset {
        let window = ContextSizeResolver.resolve(modelId: snapshot.model)
        let effectiveToolsOff = resolveEffectiveToolsOff(
            toolsDisabled: snapshot.toolsDisabled,
            globalToolsDisabled: snapshot.globalToolsDisabled,
            sizeClassDisablesTools: window.sizeClass.disablesTools,
            executionMode: executionMode
        )
        let contextDisable = ContextDisableInfo.from(
            sizeClass: window.sizeClass,
            modelId: snapshot.model,
            contextLength: window.contextLength,
            agentToolsOff: snapshot.toolsDisabled,
            agentMemoryOff: snapshot.memoryDisabled
        )
        let configuredSpawn = configuredSpawnPools(snapshot: snapshot)
        let spawnTargets =
            effectiveToolsOff
            ? .empty
            : SpawnDescriptors.resolveForPreview(
                agentIDs: configuredSpawn.agents,
                launcherModelOverride: configuredSpawn.launcherModelOverride,
                workspaceAgents: configuredSpawn.workspaceAgents
            )
        let tools = resolveTools(
            snapshot: snapshot,
            executionMode: executionMode,
            toolsDisabled: effectiveToolsOff,
            spawnTargets: spawnTargets
        )
        let alwaysLoadedNames = resolveAlwaysLoadedNames(
            tools: tools,
            executionMode: executionMode,
            frozenAlwaysLoadedNames: nil
        )
        // Static manifest is query-independent, so the preview can render the
        // exact section the next real send will emit — keeping the budget
        // popover honest about the enabled-capabilities cost.
        let enabledManifest = resolveEnabledManifest(
            snapshot: snapshot,
            agentId: snapshot.agentId,
            tools: tools,
            executionMode: executionMode,
            effectiveToolsOff: effectiveToolsOff,
            frozenManifest: nil,
            trace: nil
        )
        return ResolvedToolset(
            tools: tools,
            sessionBaselineTools: tools,
            enabledManifest: enabledManifest,
            alwaysLoadedNames: alwaysLoadedNames,
            spawnTargets: spawnTargets,
            contextDisable: contextDisable,
            sizeClass: window.sizeClass,
            effectiveToolsOff: effectiveToolsOff,
            capabilityPromptSectionsEnabled: true,
            prefersCompactPrompt: window.prefersCompactPrompt
        )
    }

    /// Surface a "sandbox unavailable" notice when the agent wants sandbox
    /// tools but registration couldn't provide them — otherwise the model
    /// hallucinates sandbox calls that never get a result, or routes the
    /// task to the host instead.
    @MainActor
    private static func appendSandboxUnavailableNotice(
        composer: inout SystemPromptComposer,
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        executionMode: ExecutionMode,
        trace: TTFTTrace?
    ) {
        guard !executionMode.usesSandboxTools,
            snapshot.autonomousEnabled,
            let reason = SandboxToolRegistrar.shared.unavailabilityReason(for: agentId)
        else { return }
        composer.append(
            .dynamic(
                id: "sandboxUnavailable",
                label: L("Sandbox Unavailable"),
                content: Self.sandboxUnavailableNotice(reason: reason)
            )
        )
        trace?.set("sandboxUnavailable", reason.kind.rawValue)
    }

    /// Build the "sandbox not ready" notice, branching on failure kind so
    /// transient startup races read as "try again" while hard failures
    /// suggest the user open the Sandbox settings panel.
    private static func sandboxUnavailableNotice(
        reason: SandboxToolRegistrar.UnavailabilityReason
    ) -> String {
        let (situation, guidance): (String, String) = {
            switch reason.kind {
            case .containerUnavailable:
                return (
                    "The sandbox container is still starting up — the user enabled "
                        + "autonomous execution but the container hasn't reported running yet.",
                    "Help with whatever doesn't need sandbox tools (explain, draft files "
                        + "inline, ask a clarifying question). Mention that the sandbox is "
                        + "still spinning up so the user can retry once it comes online."
                )
            case .startupFailed:
                return (
                    "The sandbox container failed to start. Detail: \(reason.message)",
                    "Tell the user the sandbox couldn't start and suggest opening the "
                        + "Sandbox settings panel to retry or inspect the failure. Then "
                        + "help with whatever doesn't need sandbox tools."
                )
            case .vmnetOwnedByOtherProcess:
                return (
                    "The sandbox VM is currently owned by another Osaurus process. "
                        + "Detail: \(reason.message)",
                    "Tell the user which process owns the sandbox and ask them to stop "
                        + "that app or eval run; the Sandbox unavailable chip under the "
                        + "message box can quit it or retry. Do not repeatedly retry "
                        + "sandbox startup in this task."
                )
            case .provisioningFailed:
                return (
                    "The sandbox container is running, but provisioning this agent "
                        + "inside it failed. Detail: \(reason.message)",
                    "Tell the user provisioning failed and suggest toggling autonomous "
                        + "execution off and on, or restarting the app. Then help with "
                        + "anything that doesn't need sandbox tools."
                )
            }
        }()

        return """
            ## Sandbox not ready

            \(situation)

            Sandbox tools (file IO, shell, etc.) are NOT in your tool list this \
            turn. Do not invent or guess sandbox tool names — they will not run.

            \(guidance)
            """
    }

    /// Emit structured tool diagnostics so silent "model can't see the
    /// tools" failures are visible in logs and traces.
    ///
    /// Single line carries every dimension that decides the schema:
    ///   - `mode` / `executionMode`: requested + resolved
    ///   - `source`: where the tools came from this turn
    ///   - `count` / `names`: actual schema delivered
    ///   - `frozen` / `additive` / `loaded`: snapshot bookkeeping —
    ///     `frozen` is the snapshot size from turn 1, `additive` is the
    ///     count of late-arriving sandbox tools that joined via the
    ///     carve-out, `loaded` is the running `capabilities_load` union.
    @MainActor
    private static func emitToolDiagnostics(
        snapshot: AgentConfigSnapshot,
        toolset: ResolvedToolset,
        executionMode: ExecutionMode,
        frozenAlwaysLoadedNames: LoadedTools?,
        additionalToolNames: LoadedTools,
        trace: TTFTTrace?
    ) {
        let tools = toolset.tools
        let toolSource = resolveToolSource(
            toolMode: snapshot.toolMode,
            effectiveToolsOff: toolset.effectiveToolsOff
        )
        let sandboxStatus = String(describing: SandboxManager.State.shared.status)
        let sortedNames = tools.map { $0.function.name }.sorted()
        let frozenSize = frozenAlwaysLoadedNames?.count ?? 0
        let additiveCount = countAdditiveSandboxTools(
            in: sortedNames,
            frozen: frozenAlwaysLoadedNames
        )

        debugLog(
            "[Context:tools] mode=\(snapshot.toolMode) source=\(toolSource) autonomous=\(snapshot.autonomousEnabled) sandboxStatus=\(sandboxStatus) executionMode=\(executionMode) count=\(tools.count) frozen=\(frozenSize) additive=\(additiveCount) loaded=\(additionalToolNames.count) names=[\(sortedNames.joined(separator: ", "))]"
        )
        emitAutonomousWarningsIfNeeded(
            tools: tools,
            executionMode: executionMode,
            autonomousEnabled: snapshot.autonomousEnabled,
            sandboxStatus: sandboxStatus
        )
        trace?.set("toolMode", String(describing: snapshot.toolMode))
        trace?.set("toolSource", toolSource)
        trace?.set("autonomous", snapshot.autonomousEnabled ? "1" : "0")
        trace?.set("sandboxStatus", sandboxStatus)
        trace?.set("toolFrozen", frozenSize)
        trace?.set("toolAdditive", additiveCount)
        trace?.set("toolLoaded", additionalToolNames.count)
    }

    /// Where this turn's tool list came from. `disabled` trumps everything;
    /// manual trumps the always-loaded fallback. (Under Design C the auto-mode
    /// schema is always the fixed always-loaded hot set plus `capabilities_load`
    /// picks — there is no per-turn preflight source.)
    private static func resolveToolSource(
        toolMode: ToolSelectionMode,
        effectiveToolsOff: Bool
    ) -> String {
        if effectiveToolsOff { return "disabled" }
        return toolMode == .manual ? "manual" : "alwaysLoaded"
    }

    /// Count how many resolved tools entered the schema via the additive
    /// sandbox carve-out (not in the frozen snapshot but registered as a
    /// built-in sandbox tool late). Returns 0 on the first turn (no snapshot).
    @MainActor
    private static func countAdditiveSandboxTools(
        in toolNames: [String],
        frozen: LoadedTools?
    ) -> Int {
        guard let frozen else { return 0 }
        let liveSandboxNames = ToolRegistry.shared.builtInSandboxToolNamesSnapshot
        return toolNames.reduce(into: 0) { count, name in
            if !frozen.contains(name), liveSandboxNames.contains(name) {
                count += 1
            }
        }
    }

    /// Surface the two failure shapes that look identical to the user
    /// (model produced no useful response) but have different root causes:
    /// empty tool list (autonomous on but registry empty) vs sandbox tools
    /// missing while autonomous is on (provisioning likely threw).
    private static func emitAutonomousWarningsIfNeeded(
        tools: [Tool],
        executionMode: ExecutionMode,
        autonomousEnabled: Bool,
        sandboxStatus: String
    ) {
        guard autonomousEnabled else { return }
        if tools.isEmpty {
            debugLog(
                "[Context:tools] WARNING: autonomous execution is enabled but the resolved tool list is empty. The model will not be able to act on the user's request. sandboxStatus=\(sandboxStatus)."
            )
        } else if !executionMode.usesSandboxTools {
            debugLog(
                "[Context:tools] WARNING: autonomous execution is enabled but real sandbox tools are not registered — system prompt will carry the 'Sandbox not ready' notice. sandboxStatus=\(sandboxStatus). If sandboxStatus is 'running', SandboxAgentProvisioner.ensureProvisioned likely threw — check earlier [Sandbox] log lines."
            )
        }
    }

    /// Code-only workspace tools a request can load through `capabilities`
    /// but that are not in `baselineNames`, filtered by the agent toggles
    /// `resolveTools` applies. Pass the frozen session baseline, not the live
    /// schema, so the prompt line naming them stays byte-stable after a load.
    static func workspaceDeferredLoadableNames(
        snapshot: AgentConfigSnapshot,
        baselineNames: Set<String>
    ) -> Set<String> {
        var names: Set<String> = []
        if snapshot.webSearchEnabled { names.insert("web_search") }
        if snapshot.artifactsEnabled { names.insert("share_artifact") }
        if !snapshot.workingFolderReadOnly {
            names.formUnion(ToolRegistry.codeWorkspaceDeferredHostFolderToolNames)
        }
        return names.subtracting(baselineNames)
    }

    /// Resolve the full tool set for a request: built-in + manual picks,
    /// plus any tools the agent has loaded mid-session via `capabilities_load`,
    /// deduped, then sorted into a stable canonical order.
    ///
    /// Manual mode is strict: only the user's explicitly selected tools are
    /// included, with one exception — when `executionMode` requires sandbox
    /// tools (autonomous execution), the sandbox built-ins are always added so
    /// the agent can act. Group 1 (selection) and Group 2 (sandbox) are
    /// orthogonal: enabling sandbox does not weaken the manual selection in
    /// any other way.
    ///
    /// `additionalToolNames` is honoured in both modes so tools the agent has
    /// already loaded mid-session survive across composes (the chat / work
    /// session caches feed this from their `SessionToolState`).
    ///
    /// Output is sorted via `canonicalToolOrder` so the chat-template-rendered
    /// `<tools>` block is byte-stable across sends — required for the MLX
    /// paged KV cache to reuse the prefix.
    @MainActor
    static func resolveTools(
        agentId: UUID,
        executionMode: ExecutionMode,
        toolsDisabled: Bool = false,
        query _: String = "",
        additionalToolNames: LoadedTools = [],
        frozenAlwaysLoadedNames: LoadedTools? = nil,
        frozenToolSpecs: [Tool]? = nil,
        spawnTargets: SpawnTargetAvailabilitySnapshot? = nil,
        forceCodeOnlyWorkspace: Bool = false
    ) -> [Tool] {
        let snapshot = AgentConfigSnapshot.capture(
            agentId: agentId,
            requestToolsDisabled: toolsDisabled
        )
        return resolveTools(
            snapshot: snapshot,
            executionMode: executionMode,
            toolsDisabled: toolsDisabled,
            additionalToolNames: additionalToolNames,
            frozenAlwaysLoadedNames: frozenAlwaysLoadedNames,
            frozenToolSpecs: frozenToolSpecs,
            spawnTargets: spawnTargets,
            forceCodeOnlyWorkspace: forceCodeOnlyWorkspace
        )
    }

    /// Resolve the model-visible sandbox control plane from the request's
    /// captured agent configuration. Registry membership is only availability;
    /// these gates are the authorization decision for both schema and execution
    /// scope. The init placeholder is the sole non-sandbox-mode exception.
    @MainActor
    static func visibleSandboxControlPlaneToolNames(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode
    ) -> Set<String> {
        guard snapshot.autonomousEnabled else { return [] }

        let registered = ToolRegistry.shared.builtInSandboxToolNamesSnapshot
            .intersection(ToolRegistry.sandboxControlPlaneToolNames)
        if !executionMode.usesSandboxTools {
            return registered.intersection([BuiltinSandboxTools.initPendingToolName])
        }

        var visible = registered
        visible.remove(BuiltinSandboxTools.initPendingToolName)
        if !snapshot.canCreatePlugins {
            visible.remove("sandbox_plugin_register")
        }
        if snapshot.autonomousConfig?.backgroundProcessEnabled != true {
            visible.remove("sandbox_process")
        }
        return visible
    }

    /// Optional built-ins this agent has switched off. Custom agents only;
    /// a session `capabilities_load` or a manual pick still keeps one.
    static func disabledOptionalToolNames(_ snapshot: AgentConfigSnapshot) -> Set<String> {
        var names: Set<String> = []
        if !snapshot.calculatorEnabled { names.insert(CalculatorTool.toolName) }
        if !snapshot.redactionToolsEnabled { names.formUnion(ToolRegistry.redactionToolNames) }
        if !snapshot.taskChecklistEnabled { names.formUnion(["todo", "complete"]) }
        if !snapshot.clarifyEnabled { names.insert("clarify") }
        if !snapshot.artifactsEnabled { names.insert("share_artifact") }
        if !snapshot.skillsEnabled { names.insert(SkillAddTool.toolName) }
        return names
    }

    @MainActor
    static func resolveTools(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode,
        toolsDisabled: Bool = false,
        query _: String = "",
        additionalToolNames: LoadedTools = [],
        frozenAlwaysLoadedNames: LoadedTools? = nil,
        frozenToolSpecs: [Tool]? = nil,
        spawnTargets: SpawnTargetAvailabilitySnapshot? = nil,
        forceCodeOnlyWorkspace: Bool = false
    ) -> [Tool] {
        guard !toolsDisabled else { return [] }
        let forceCodeOnlyWorkspace = forceCodeOnlyWorkspace || snapshot.codeModeEnabled

        let isManual = snapshot.toolMode == .manual
        // In agent mode nothing loads tools mid-session. Behind the gateway,
        // only the hot set joins the schema as native tools; native-all puts
        // every granted dynamic tool there. Either way later turns keep only
        // what the frozen baseline already holds.
        let gatewayExposed = snapshot.isOrchestratorAgent && !isManual
            && OrchestratorCapabilityExposure.current == .gateway
        let additionalToolNames: LoadedTools = {
            guard snapshot.isOrchestratorAgent, !isManual else { return additionalToolNames }
            var native: Set<String> =
                gatewayExposed
                ? Set(CapabilityIndexStore.snapshot().hotSet)
                : Set(ToolRegistry.shared.listDynamicTools().map(\.name))
                    .filter { ToolRegistry.shared.isDynamicToolGranted($0, agentId: snapshot.agentId) }
            if let frozenToolSpecs { native.formIntersection(frozenToolSpecs.map(\.function.name)) }
            return additionalToolNames.union(native)
        }()
        let visibleSandboxControlPlane = visibleSandboxControlPlaneToolNames(
            snapshot: snapshot,
            executionMode: executionMode
        )

        var byName: [String: Tool] = [:]

        func add(_ specs: [Tool], replacingExisting: Bool = false) {
            for spec in specs where byName[spec.function.name] == nil {
                byName[spec.function.name] = spec
            }
            if replacingExisting {
                for spec in specs {
                    byName[spec.function.name] = spec
                }
            }
        }

        // Filter rule for always-loaded specs:
        //   - on turn 1 (`frozenAlwaysLoadedNames == nil`) keep everything,
        //   - on turn N intersect with the snapshot to keep the schema
        //     byte-stable for KV-cache reuse, plus an additive carve-out so
        //     sandbox tools that registered late (the init placeholder or real
        //     tools after provisioning) join the schema instead of being
        //     suppressed forever as "new mid-session tools".
        // Delegation is also recomputed: creating or repairing the first
        // runnable target must make run_workflow available in this existing
        // conversation. The current target and capability gates below still
        // remove it when delegation is unavailable or disabled.
        // Late-arriving plugin / MCP tools still need explicit
        // `capabilities_load` to appear — that path is the only sanctioned
        // way to grow the dynamic surface mid-session.
        let liveSandboxNames = ToolRegistry.shared.builtInSandboxToolNamesSnapshot
        let filtered: ([Tool]) -> [Tool] = { specs in
            specs.filter { spec in
                let name = spec.function.name
                guard let frozen = frozenAlwaysLoadedNames else { return true }
                return frozen.contains(name) || liveSandboxNames.contains(name)
                    || name == RunWorkflowTool.toolName
            }
        }

        // Always-loaded baseline: built-ins (agent loop, share_artifact,
        // capability discovery) + sandbox/folder runtime when the mode is
        // active. Per-agent gated built-ins (render_chart, speak,
        // search_memory, scheduler trio) and `db_*` enter the baseline here
        // but are stripped below unless the agent opts in. The first-turn baseline
        // uses compact schema skeletons; manual picks and `capabilities_load`
        // replace those skeletons with full specs when a task proves it needs
        // the heavier argument contract. Custom agents on models outside the
        // compact-prompt class keep the full specs: the trimmed one-liners drop
        // examples and argument rules a larger model can afford and uses. The
        // Default agent's turn-1 schema has a fixed budget at every size.
        let compactBaseline =
            snapshot.isRouterOrchestrator
            || ContextSizeResolver.resolve(modelId: snapshot.model).prefersCompactPrompt
        let compactBaselineSpec: (Tool) -> Tool = { compactBaseline ? compactBootstrapSpec($0) : $0 }
        let baseline = filtered(ToolRegistry.shared.alwaysLoadedSpecs(mode: executionMode))
            .map(compactBaselineSpec)
        add(baseline)

        // Design C: the auto-mode schema is the fixed hot set above plus
        // `capabilities_load` picks (`additionalToolNames`, below). There is
        // no per-turn preflight injection — capability breadth is grounded in
        // the static manifest instead. Manual mode still honours the user's
        // explicit selection.
        if isManual, let manualNames = snapshot.manualToolNames {
            add(ToolRegistry.shared.specs(forTools: manualNames), replacingExisting: true)
        }

        if !additionalToolNames.isEmpty {
            add(
                ToolRegistry.shared.specs(forTools: Array(additionalToolNames)),
                replacingExisting: true
            )
        }

        // Code-only host folders defer web_search, search_and_extract, and
        // share_artifact behind `capabilities` in auto mode so coding sessions
        // start with a lean tool surface (~1.1K fewer tokens) while keeping
        // every capability discoverable and loadable on demand.
        let isCodeOnlyAutoWorkspace = Self.isCodeOnlyAutoWorkspace(
            toolMode: snapshot.toolMode, executionMode: executionMode, force: forceCodeOnlyWorkspace)
        let defersWebTools =
            isCodeOnlyAutoWorkspace
            || Self.isCodeModeSandbox(
                toolMode: snapshot.toolMode, executionMode: executionMode, force: forceCodeOnlyWorkspace)
        let webToolsRequestedInSession = !additionalToolNames.isDisjoint(with: ["web_search", "search_and_extract"])

        // Web search enabled means BOTH halves of the web pipeline are in the
        // schema together: discovery (`web_search`) and retrieval
        // (`search_and_extract`). In code-only auto workspaces and Code Mode
        // sandbox runs they stay deferred until either half is loaded via
        // `capabilities` (which pulls both in). Everywhere else they load
        // eagerly on turn 1.
        if !isManual, snapshot.webSearchEnabled,
            !defersWebTools || webToolsRequestedInSession
        {
            add(
                ToolRegistry.shared.specs(forTools: ["web_search", "search_and_extract"]),
                replacingExisting: true
            )
        }

        // Proactive channel publishing: expose the ONE narrow, binding-scoped
        // publish tool whenever this agent has usable outbound destination
        // bindings. The broad `agent_channel_*` catalog stays deferred behind
        // `capabilities_load` — the publish tool cannot address raw
        // connections/rooms, only operator-approved bindings, so surfacing it
        // directly is safe and lets scheduled/self-scheduled runs publish
        // without a discovery round-trip.
        if !isManual, snapshot.hasChannelPublishDestinations {
            add(ToolRegistry.shared.specs(forTools: [AgentChannelPublishTool.toolName]))
        }

        // Agent calls: loaded on demand. Only an agent the user let call on its
        // own ("Call You") holds `call_user` from the start: nobody asks it to.
        let offersCalls = AgentCallPolicy.shared.offersTools(to: snapshot.agentId)
        let callsOnItsOwn = offersCalls && AgentCallPolicy.shared.isAllowed(snapshot.agentId)
        if callsOnItsOwn {
            add(ToolRegistry.shared.specs(forTools: [CallUserTool.toolName]).map(compactBaselineSpec))
        }

        // Per-agent built-in tool gates. These tools are registered as
        // built-ins (so direct execution + ChatView interception still
        // work) but stripped from the auto-mode schema unless the agent
        // opts in — keeping the always-loaded surface lean by default.
        // `search_memory` is gated independently of the memory disable
        // switch (that switch governs injection + recording, this one
        // governs mid-session recall via the tool). The Agent DB feature
        // (spec §6) `db_*` tools are gated the same way; the system prompt
        // composer also skips the DB onboarding block when `dbEnabled` is
        // false (both read `AgentConfigSnapshot.dbEnabled`).
        //
        // All gates honor the same two carve-outs uniformly:
        //   - Manual tool-selection mode is left untouched: there the user
        //     curates the list, so the baseline built-ins they see stay
        //     (db_* included — consistency with the other gated built-ins).
        //   - In auto mode, a tool pulled in via `additionalToolNames`
        //     (a `capabilities_load`) survives — a deliberate "I want this"
        //     signal. The gate only trims the default baseline, not picks.
        // Manual mode used to skip this block entirely ("the user curates the
        // list"), but the picker only lets the user tick DYNAMIC tools —
        // built-ins are always-loaded rows — so the grant toggles (Web
        // Search, Charts, Speak, Memory, DB, Scheduling, Knowledge) were the
        // only way to turn a built-in off, and in manual mode they did
        // nothing: Web Search OFF still exposed `web_search` /
        // `search_and_extract`. The strips now run in both modes; explicit
        // picks (a session `capabilities_load`, or a ticked manual name)
        // stay exempt as the deliberate "I want this" signal.
        do {
            var keep = additionalToolNames
            if isManual, let manualNames = snapshot.manualToolNames {
                keep.formUnion(manualNames)
            }
            if !snapshot.dbEnabled {
                for name in agentDBToolNames where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
            if !snapshot.renderChartEnabled, !keep.contains("render_chart") {
                byName.removeValue(forKey: "render_chart")
            }
            if !snapshot.speakEnabled, !keep.contains("speak") {
                byName.removeValue(forKey: "speak")
            }
            if !snapshot.searchMemoryEnabled, !keep.contains("search_memory") {
                byName.removeValue(forKey: "search_memory")
            }
            if !snapshot.searchMemoryEnabled || snapshot.memoryDisabled, !keep.contains("remember") {
                byName.removeValue(forKey: "remember")
            }
            if !snapshot.webSearchEnabled {
                for name in ["web_search", "search_and_extract"] where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
            if !snapshot.selfSchedulingEnabled {
                for name in schedulerToolNames where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
            if !snapshot.knowledgeEnabled {
                for name in knowledgeToolNames where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
            if !snapshot.knowledgeCuratorEnabled {
                for name in knowledgeCuratorToolNames where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
            // The router Orchestrator's surface is its own allowlist below.
            if !snapshot.isRouterOrchestrator {
                for name in disabledOptionalToolNames(snapshot) where !keep.contains(name) {
                    byName.removeValue(forKey: name)
                }
            }
        }

        // `ask_owner` belongs to a shared-agent run whose caller isn't the
        // owner; the agent-run endpoint adds it there. Never a baseline tool.
        byName.removeValue(forKey: AskOwnerTool.toolName)

        // Phone calls off, or no device rings: no load or manual pick brings
        // the call tools back.
        if !offersCalls {
            for name in SyncAgentCalls.toolNames { byName.removeValue(forKey: name) }
        }

        // Built-in Apple apps: authoritative per-agent gate. Every tool of an
        // app the agent has NOT enabled is stripped in BOTH auto and manual
        // mode, with no `additionalToolNames` / ticked-manual-name bypass —
        // the Abilities → Tools toggle is the only switch (a stale
        // `manualToolNames` entry or a session `capabilities_load` must not
        // resurrect a tool the user turned off). `ToolRegistry.execute`
        // enforces the same gate at call time. The Default agent is
        // additionally excluded wholesale by `orchestratorExcludedToolNames`.
        for name in AppleApp.disabledToolNames(enabled: snapshot.enabledAppleApps) {
            byName.removeValue(forKey: name)
        }
        // Authoritative per-agent subagent gates, driven by ONE loop over the
        // capability registry (no per-kind branches here) so adding a kind needs
        // no edit to this strip. Each capability's `gate` decides the rule:
        //   * .perAgent (computer_use): stripped whenever the agent's own flag
        //     is off — in BOTH auto and manual mode, with no `additionalToolNames`
        //     bypass. The Default agent is additionally excluded by the allowlist
        //     filter below, so it stays a custom-agent-only capability.
        //   * .delegation (spawn / image): visibility comes from the shared
        //     `SubagentToolVisibility` resolver (Default-vs-custom predicate:
        //     Default → global pool / image switch; custom → its own
        //     per-agent toggle + spawnable allow-list). Computed ONCE here and
        //     reused by the default-agent allowlist below; the HTTP agent-run
        //     path reads the same resolver (BUG E parity guard).
        //   * .sandboxExec: never stripped here (gated by sandbox registration,
        //     not the schema strip).
        // Installed-capability gate for `image`: the per-agent switch can be on,
        // but with no ready on-device image model the tool is still withheld
        // (and, with a gen model but no edit model, narrowed to a generation-only
        // schema below). Read off the warmed picker cache; `resolveTools` is
        // @MainActor, so this synchronous read is safe.
        let imageCache = ModelPickerItemCache.shared
        let hasReadyImageEditModel = imageCache.hasReadyImageEditModel
        var visibleDelegation = SubagentToolVisibility.visibleDelegationToolNames(
            agentId: snapshot.agentId,
            snapshot: snapshot,
            config: SubagentConfigurationStore.snapshot(),
            hasReadyImageModel: imageCache.hasReadyImageModel,
            hasReadyVideoModel: imageCache.hasReadyVideoGenerationModel
        )
        // Recursion guard for TRUE agent delegation: a `.delegation`-sourced
        // session IS a spawned child (a real dispatched chat of the target
        // agent), so it must never hand work on — strip `run_workflow`
        // regardless of the target agent's own delegation configuration.
        // `ChatSession.send` rebinds `currentSessionSource` from the
        // session's persisted source on every turn, so the strip holds for
        // follow-up turns (background-task quick replies) too, keeping the schema
        // stable across the whole delegated session.
        if snapshot.isOrchestratorAgent {
            // Its helpers count as agents, not only the custom ones. Behind
            // the gateway the tool is always there, so creating the first
            // agent doesn't grow the schema.
            if CapabilityIndexScope.includesTeam, gatewayExposed || !OrchestratorTargets.agents().isEmpty {
                visibleDelegation.insert(RunWorkflowTool.toolName)
            } else {
                visibleDelegation.remove(RunWorkflowTool.toolName)
            }
        }
        if ChatExecutionContext.currentSessionSource == .delegation {
            visibleDelegation.remove(RunWorkflowTool.toolName)
            // `clarify` asks the USER a question, but a delegated child's
            // requester is the orchestrator model — the parent dispatcher
            // would sit blind on `.waitingForInput` until its wall-clock
            // budget expires. Same contract as the legacy bounded child
            // (`TextSubagentKind.isExcludedChildTool`). The child should
            // answer from its instructions or state assumptions instead.
            byName.removeValue(forKey: "clarify")
        }
        // `prompt_working_folder` opens a folder picker on the chat window:
        // only an attended chat with NO execution root can act on it (see
        // `PromptWorkingFolderTool.shouldExpose`). Stripped in both modes —
        // a manual tick or session load cannot conjure a picker for a run
        // that has no window.
        if ChatExecutionContext.folderAccessIssue != nil || !PromptWorkingFolderTool.shouldExpose(
            executionMode: executionMode,
            source: ChatExecutionContext.currentSessionSource,
            sandboxEnabled: snapshot.autonomousEnabled
                && SandboxManager.State.shared.availability.isAvailable
        ) {
            byName.removeValue(forKey: PromptWorkingFolderTool.toolName)
        }
        for capability in SubagentCapabilityRegistry.all {
            switch capability.gate {
            case .perAgent:
                if capability.perAgentFlag?.enabled(in: snapshot) == false {
                    for name in capability.toolNames { byName.removeValue(forKey: name) }
                }
            case .delegation:
                for name in capability.toolNames where !visibleDelegation.contains(name) {
                    byName.removeValue(forKey: name)
                }
            case .sandboxExec:
                break
            }
        }

        // Orchestrator surface:
        //   * For the Default agent, hard-restrict to the routing surface
        //     (`orchestratorAllowedToolNames`). Osaurus questions and changes
        //     go through `configurator_handoff`, so every configure tool is
        //     stripped, not just the excluded names.
        //     `additionalToolNames` still unions in so a custom-agent-style
        //     mid-session load never gets stripped here.
        //   * For every other agent, strip the configure and Orchestrator
        //     tools wholesale. The Orchestrator in agent mode takes this
        //     path too but keeps the configure tools.
        if snapshot.isRouterOrchestrator {
            var allowed = ToolRegistry.orchestratorAllowedToolNames
                .union(additionalToolNames)
            if !snapshot.hasOrchestratorWorkflows { allowed.remove(RunWorkflowTool.toolName) }
            // Settings → Orchestrator stores a manual list too, and until now
            // nothing read it: ticking a plugin tool for the Orchestrator was
            // inert (its specs were added at the top of resolveTools, then
            // filtered out by this allowlist). A ticked name is the same
            // explicit pick a session load is.
            if isManual, let manualNames = snapshot.manualToolNames {
                allowed.formUnion(manualNames)
            }
            // The delegation tools `visibleDelegation` resolved on for the
            // Default agent (spawn was subtracted above; image when the global
            // switch is on). The first actual call prompts for permission.
            allowed.formUnion(visibleDelegation)
            // The Default agent may own destination bindings too; the narrow
            // publish tool follows them (never the broad channel catalog).
            if snapshot.hasChannelPublishDestinations {
                allowed.insert(AgentChannelPublishTool.toolName)
            }
            // Browser Use is a custom-agent capability (like `computer_use`):
            // the Default agent never gets it, so it stays off this allowlist
            // even if a stray snapshot carries the flag.

            // Orchestrator invariant: worker-owned tools (`share_artifact`,
            // folder tools) and the configure surface never reach the
            // orchestrator's schema, not even via `additionalToolNames` or a
            // ticked manual name.
            allowed.subtract(ToolRegistry.orchestratorExcludedToolNames)
            allowed.subtract(ToolRegistry.configureToolNames)
            allowed.subtract(ToolRegistry.agentCreationToolNames)
            byName = byName.filter { allowed.contains($0.key) }
        } else if snapshot.agentId == Agent.architectId {
            byName = byName.filter { ToolRegistry.architectAllowedToolNames.contains($0.key) }
            if let inspect = byName["osaurus_inspect"] {
                byName["osaurus_inspect"] = OsaurusInspectTool.architectSpec(inspect)
            }
        } else if snapshot.agentId == Agent.configuratorId {
            // The New Agent chat: the draft, the read-only guide and
            // inspect, and `clarify`. Nothing that writes settings.
            byName = byName.filter { ToolRegistry.configuratorCreationToolNames.contains($0.key) }
        } else {
            var stripped = ToolRegistry.configureToolNames.union(ToolRegistry.architectToolNames)
                .union(ToolRegistry.agentCreationToolNames)
            if snapshot.isOrchestratorAgent {
                stripped.subtract(ToolRegistry.orchestratorAgentConfigureToolNames)
                for spec in ToolRegistry.shared.specs(forTools: Array(ToolRegistry.orchestratorAgentConfigureToolNames)) {
                    byName[spec.function.name] = spec
                }
            }
            for name in stripped {
                byName.removeValue(forKey: name)
            }
            for name in ToolRegistry.orchestratorRoutingToolNames where name != "clarify" {
                byName.removeValue(forKey: name)
            }
            // A custom agent with delegation on hands work to its agents
            // through `run_workflow` on their wrappers.
            if visibleDelegation.contains(RunWorkflowTool.toolName) {
                for spec in ToolRegistry.shared.specs(forTools: [RunWorkflowTool.toolName]) {
                    byName[spec.function.name] = spec
                }
            }
            // Agents → Workflows: each enabled workflow is its own tool.
            for spec in ToolRegistry.shared.specs(forTools: snapshot.workflowToolNames) {
                byName[spec.function.name] = spec
            }
        }

        // Sandbox-override surface: when the per-agent Tools toggle is off and
        // the ONLY reason tools resolved at all is the sandbox execution grant
        // (see `resolveEffectiveToolsOff` — reaching here past the guard with
        // `snapshot.toolsDisabled` set means it can't be the global/size-class
        // path), expose only the sandbox primitives + the agent-loop tools.
        // The capability-discovery gateway (`capabilities_discover` /
        // `capabilities_load`) and every per-agent plugin capability are
        // dropped, so a "chat-only + sandbox" agent runs code and curls live
        // data itself but can't reach the plugin ecosystem. Any plugin tools a
        // prior turn loaded into `additionalToolNames` are filtered out too.
        // The composer's discovery / grounding / nudge sections gate on the
        // resolved schema, so removing discovery here cascades automatically
        // (no nudge; the tool-name-free base grounding variant).
        if snapshot.toolsDisabled, executionMode.usesSandboxTools {
            let allowed = ToolRegistry.coreWorkspaceToolNames
                .union(visibleSandboxControlPlane)
                .union(Self.agentLoopToolNames)
            byName = byName.filter { allowed.contains($0.key) }
        }

        // Generation-only image schema: when `image` survived the gates but no
        // ready edit model is installed, swap it to the edit-free variant (no
        // `source_paths` / `strength`, generation-only description) so the model
        // is never offered an edit it can't run. Generation still works because a
        // gen model is present. Mirror the baseline's first-turn compaction
        // unless the tool was loaded explicitly (manual pick / capabilities_load),
        // so the swapped spec sits at the same compaction level the edit-capable
        // spec would have — byte-stable per availability state for KV reuse.
        if byName["image"] != nil, !hasReadyImageEditModel {
            let imageLoadedExplicitly =
                additionalToolNames.contains("image")
                || (isManual && (snapshot.manualToolNames?.contains("image") ?? false))
            let genOnly = ImageTool.generationOnlySpec()
            byName["image"] = imageLoadedExplicitly ? genOnly : compactBaselineSpec(genOnly)
        }

        // The chat contract exposes one compact capability gateway. Keep the
        // legacy discover/load registrations executable for non-chat callers,
        // but never publish both concepts to a custom agent.
        if !snapshot.isRouterOrchestrator {
            byName.removeValue(forKey: "capabilities_discover")
            byName.removeValue(forKey: "capabilities_load")
        }
        // Agent mode's schema is fixed for the session: no loader grows it.
        // Everything installed is reached through the one gateway instead.
        if snapshot.isOrchestratorAgent {
            byName.removeValue(forKey: "capabilities")
            if !snapshot.toolsDisabled {
                let own =
                    [WorkingNotesTool.toolName] + (gatewayExposed ? [CapabilityGatewayTool.toolName] : [])
                    + (ReadFoldTool.conversation != nil ? [ReadFoldTool.toolName] : [])
                for spec in ToolRegistry.shared.specs(forTools: own) {
                    byName[spec.function.name] = spec
                }
            }
        }

        // Freeze the exact first-compose payload for every baseline tool that
        // remains visible after the current permission/feature gates. Names
        // alone are not sufficient: a schema can change while its registration
        // and name remain identical (an MCP server re-registering a tool on
        // reconnect, a plugin reload, a sandbox tool re-registered with new
        // agent context). Such a change rewrites the tokenizer prefix and
        // defeats disk-L2 reuse. Built-in baseline schemas are immutable by
        // contract (see WebSearchTool.parameters) — this freeze is the
        // backstop for dynamically registered tools.
        //
        // A tool explicitly loaded this session is the intentional exception:
        // `capabilities_load` must still be able to upgrade a compact
        // bootstrap schema to the live full contract. Newly registered tools
        // absent from the frozen baseline likewise remain live.
        if let frozenToolSpecs {
            let frozenByName = Dictionary(
                uniqueKeysWithValues: frozenToolSpecs.map { ($0.function.name, $0) }
            )
            for name in Array(byName.keys)
            where !additionalToolNames.contains(name) {
                if let frozen = frozenByName[name] {
                    byName[name] = frozen
                }
            }
        }

        // The baseline schema above is deliberately frozen for prefix-cache
        // stability, but delegation targets and the per-launcher batch limit
        // are request-local authorization guidance. Apply those constraints
        // AFTER restoring frozen payloads so a settings edit cannot leave the
        // model advertising stale targets or a stale maxItems value. Reapplying
        // the same normalized constraints is byte-stable, so unchanged settings
        // retain the frozen-prefix cache contract.
        //
        // Execution still enforces every allow-list and budget independently;
        // these enums are provider/local-parser guidance, not the security
        // boundary.
        let config = SubagentConfigurationStore.snapshot()
        let isDefault = snapshot.agentId == Agent.defaultId
        let configuredAgentIDs =
            snapshot.spawnConfiguration?.agentIDs
            ?? SubagentToolVisibility.effectiveSpawnableAgents(
                isDefault: isDefault,
                config: config,
                perAgentEnabled: snapshot.spawnDelegationEnabled,
                perAgentTargets: snapshot.spawnableAgentIDs
            )
        let configuredWorkspaceAgents =
            snapshot.spawnConfiguration?.workspaceAgents
            ?? SubagentToolVisibility.effectiveSpawnableWorkspaceAgents(
                isDefault: isDefault,
                config: config,
                perAgentEnabled: snapshot.spawnDelegationEnabled,
                perAgentTargets: snapshot.spawnableWorkspaceAgents
            )
        let currentTargets = spawnTargets ?? SpawnDescriptors.resolveForPreview(
            agentIDs: configuredAgentIDs,
            launcherModelOverride: configuredSpawnPools(snapshot: snapshot).launcherModelOverride,
            workspaceAgents: configuredWorkspaceAgents
        )
        let allowedAgentIDs =
            currentTargets.runnableAgentIDs
            .filter { $0 != snapshot.agentId }
        // A target with no purpose line is still delegatable; queue a
        // background summary so the next composed turn can carry one. This
        // turn's roster bytes are unchanged.
        for target in currentTargets.agents where target.description == nil {
            AgentDescriptionBackfill.shared.scheduleIfNeeded(target.id)
        }
        // A custom agent's `run_workflow` names only its own agents, the
        // same names its wrappers answer to. Workspace targets enter by
        // durable roster name, never by presence or provider state — see
        // `SpawnDescriptors` and the prefix-cache invariant in
        // `WorkspaceAgentLiveness`.
        if !snapshot.isRouterOrchestrator, let runWorkflow = byName[RunWorkflowTool.toolName] {
            let names =
                currentTargets.agents.filter { allowedAgentIDs.contains($0.id) }.map(\.name)
                + currentTargets.workspaceAgents.map(\.qualifiedName)
            if snapshot.isOrchestratorAgent {
                // Behind the gateway the index lists the names; the schema
                // stays the same whatever agents exist.
                byName[RunWorkflowTool.toolName] = RunWorkflowTool.delegationSpec(
                    runWorkflow, agentNames: gatewayExposed ? [] : OrchestratorTargets.agents().map(\.name).sorted())
            } else if names.isEmpty {
                byName.removeValue(forKey: RunWorkflowTool.toolName)
            } else {
                byName[RunWorkflowTool.toolName] = RunWorkflowTool.delegationSpec(runWorkflow, agentNames: names)
            }
        }

        // Execution mode selects the file/shell backend; it must not replace
        // the agent's enabled capability set. Workspace primitives join the
        // normal auto-mode tools, while manual mode remains the explicit user
        // selection plus those required execution primitives.
        let hasExecutionWorkspace =
            executionMode.usesHostFolderTools || executionMode.usesSandboxTools
        if !snapshot.isRouterOrchestrator || hasExecutionWorkspace {
            var allowed =
                additionalToolNames
                .union(visibleSandboxControlPlane)
            if snapshot.isOrchestratorAgent {
                allowed.formUnion(ToolRegistry.orchestratorAgentConfigureToolNames)
                allowed.insert(WorkingNotesTool.toolName)
                if ReadFoldTool.conversation != nil { allowed.insert(ReadFoldTool.toolName) }
            }
            if gatewayExposed { allowed.insert(CapabilityGatewayTool.toolName) }
            if hasExecutionWorkspace {
                add(
                    ToolRegistry.shared.specs(
                        forTools: Array(ToolRegistry.coreWorkspaceToolNames)
                    ),
                    replacingExisting: true
                )
                allowed.formUnion(ToolRegistry.coreWorkspaceToolNames)
            }
            // Redaction, file-history, and host-only workspace tools join the
            // schema only when a HOST folder is active: they resolve the
            // chat's folder root directly and have no sandbox bridge, so
            // VM-only mode must not offer them.
            if executionMode.usesHostFolderTools {
                var hostOnly = ToolRegistry.hostFolderExtraToolNames
                if !snapshot.redactionToolsEnabled {
                    hostOnly.subtract(ToolRegistry.redactionToolNames.subtracting(additionalToolNames))
                }
                if isCodeOnlyAutoWorkspace {
                    hostOnly.subtract(
                        ToolRegistry.codeWorkspaceDeferredHostFolderToolNames.subtracting(additionalToolNames)
                    )
                }
                add(
                    ToolRegistry.shared.specs(forTools: Array(hostOnly)),
                    replacingExisting: true
                )
                allowed.formUnion(hostOnly)
            }
            if snapshot.dbEnabled { allowed.formUnion(agentDBToolNames) }
            if snapshot.renderChartEnabled { allowed.insert("render_chart") }
            if snapshot.speakEnabled { allowed.insert("speak") }
            if snapshot.searchMemoryEnabled { allowed.insert("search_memory") }
            if snapshot.searchMemoryEnabled, !snapshot.memoryDisabled { allowed.insert("remember") }
            if snapshot.webSearchEnabled,
                !defersWebTools || webToolsRequestedInSession
            {
                allowed.formUnion(["web_search", "search_and_extract"])
            }
            if snapshot.selfSchedulingEnabled { allowed.formUnion(schedulerToolNames) }
            if callsOnItsOwn { allowed.insert(CallUserTool.toolName) }
            if snapshot.knowledgeEnabled { allowed.formUnion(knowledgeToolNames) }
            if snapshot.knowledgeCuratorEnabled {
                allowed.formUnion(knowledgeCuratorToolNames)
            }
            allowed.formUnion(visibleDelegation)
            if snapshot.computerUseEnabled { allowed.insert(ComputerUseTool.toolName) }
            if snapshot.browserUseEnabled { allowed.insert(BrowserUseTool.toolName) }
            allowed.formUnion(AppleApp.toolNames(for: snapshot.enabledAppleApps))
            allowed.formUnion(snapshot.workflowToolNames)
            if byName["capabilities"] != nil { allowed.insert("capabilities") }
            if snapshot.hasChannelPublishDestinations {
                allowed.insert(AgentChannelPublishTool.toolName)
            }
            if let shell = byName["shell_run"],
                !(executionMode.usesSandboxTools
                    && snapshot.autonomousConfig?.backgroundProcessEnabled == true)
            {
                byName["shell_run"] = removingProperty("background", from: shell)
            }
            if isManual, let manualNames = snapshot.manualToolNames {
                allowed.formUnion(manualNames)
            }
            // Auto-mode agents need the complete lifecycle contract together:
            // `todo` without `complete` cannot close tracked work, and omitting
            // these built-ins after registering them leaves the model unable to
            // satisfy the agent-loop guidance. Manual mode remains strict and
            // exposes lifecycle tools only when the user selected them.
            if !isManual {
                allowed.formUnion(Self.agentLoopToolNames)
                if isCodeOnlyAutoWorkspace, !additionalToolNames.contains("share_artifact") {
                    allowed.remove("share_artifact")
                }
            }
            // This unconditionally available baseline tool is part of the
            // stable schema. Query wording never adds or removes it.
            allowed.insert("get_current_time")
            allowed.insert(CalculatorTool.toolName)
            // The folder ask is a chat-surface affordance, not an agent
            // capability: if it survived the attended/folder-less strip
            // above it stays, in auto and manual mode alike.
            if byName[PromptWorkingFolderTool.toolName] != nil {
                allowed.insert(PromptWorkingFolderTool.toolName)
            }
            // The orchestrator invariant holds in workspace modes too: with
            // a working folder attached the Default agent keeps its routing
            // surface and hands every folder task to workers
            // (`orchestratorExcludedToolNames`).
            if snapshot.isRouterOrchestrator {
                allowed.formUnion(ToolRegistry.orchestratorAllowedToolNames)
                allowed.subtract(ToolRegistry.orchestratorExcludedToolNames)
                allowed.subtract(ToolRegistry.configureToolNames)
                if !snapshot.hasOrchestratorWorkflows { allowed.remove(RunWorkflowTool.toolName) }
                // A folder chip never widens the routing surface.
                var routing = ToolRegistry.orchestratorAllowedToolNames
                    .union(visibleDelegation)
                    .union(additionalToolNames)
                if snapshot.hasChannelPublishDestinations { routing.insert(AgentChannelPublishTool.toolName) }
                allowed.formIntersection(routing)
            }
            // The Architect's surface is fixed; a folder chip or a manual
            // pick never widens it.
            if snapshot.agentId == Agent.architectId {
                allowed = ToolRegistry.architectAllowedToolNames
            }
            if snapshot.agentId == Agent.configuratorId {
                allowed = ToolRegistry.configuratorCreationToolNames
            }
            byName = byName.filter { allowed.contains($0.key) }

        }

        // Previously loaded dynamic tools must not outlive the current grant.
        // Keep built-in and workspace policy in the dedicated gates above.
        byName = byName.filter {
            ToolRegistry.shared.isDynamicToolGranted(
                $0.key,
                agentId: snapshot.agentId,
                capabilityGranted: ($0.key == "search_and_extract" && snapshot.webSearchEnabled)
                    || ($0.key == AgentChannelPublishTool.toolName && snapshot.hasChannelPublishDestinations)
            )
        }

        // Request-scoped sandbox authorization is fail-closed. Direct manual
        // selection or a stale loaded-tool name must not resurrect a private
        // backend adapter or a control-plane tool whose current captured agent
        // config does not own it. `ToolExecutionScope` is seeded from this final
        // schema, binding the same decision to execution.
        for name in ToolRegistry.sandboxBackendAdapterToolNames {
            byName.removeValue(forKey: name)
        }
        for name in ToolRegistry.sandboxControlPlaneToolNames
        where !visibleSandboxControlPlane.contains(name) {
            byName.removeValue(forKey: name)
        }

        // Read-only working folder: authoritative like the Apple apps gate,
        // with no manual-pick or `capabilities_load` bypass, and after the
        // workspace union above so nothing re-adds a write tool.
        // `ToolRegistry.execute` refuses the same tools at call time. The
        // file-history tools go too: a folder nothing changes has no history.
        if snapshot.workingFolderReadOnly, executionMode.usesHostFolderTools {
            for name in ToolRegistry.readOnlyFolderBlockedToolNames.union(ToolRegistry.hostFolderHistoryToolNames) {
                byName.removeValue(forKey: name)
            }
        }

        // Eval-scoped ablation hook (nil in production): strip deferred
        // tool names from the request schema. The tools stay registered and
        // reachable via `capabilities_load`, so this measures the
        // defer-to-discovery architecture; protected names (discovery
        // gateway, agent-loop contract) always survive.
        if let experiment = PromptComposerExperimentScope.current {
            byName = Dictionary(
                uniqueKeysWithValues: experiment.filterTools(Array(byName.values))
                    .map { ($0.function.name, $0) }
            )
        }

        // Workspace tools always use the stable public compact contract.
        // Apply this after every request gate and ablation so a legacy/manual
        // selection or a schema-less backend alias cannot erase supported
        // public arguments from the final model request.
        for name in ToolRegistry.compactWorkspaceSpecToolNames {
            guard let full = byName[name] else { continue }
            byName[name] = compactWorkspaceSpec(
                full,
                executionMode: executionMode,
                backgroundProcessesEnabled:
                    executionMode.usesSandboxTools
                    && snapshot.autonomousConfig?.backgroundProcessEnabled == true,
                codeOnly: isCodeOnlyAutoWorkspace && !additionalToolNames.contains(name)
            )
        }

        let resolved = canonicalToolOrder(Array(byName.values))

        // Debug aid for the delegation tool surfacing: confirms whether
        // `run_workflow` / `image` actually reached the model's schema, per
        // the per-agent visibility resolved above.
        let hasDelegation = resolved.contains { $0.function.name == RunWorkflowTool.toolName }
        let hasImage = resolved.contains { $0.function.name == "image" }
        toolResolveLog.debug(
            "resolveTools agent=\(snapshot.agentId.uuidString, privacy: .public) run_workflow_in_schema=\(hasDelegation, privacy: .public) image_in_schema=\(hasImage, privacy: .public) toolCount=\(resolved.count, privacy: .public)"
        )

        return resolved
    }

    private static func compactWorkspaceSpec(
        _ tool: Tool,
        executionMode: ExecutionMode,
        backgroundProcessesEnabled: Bool,
        codeOnly: Bool = false
    ) -> Tool {
        let description: String
        var properties: [String: JSONValue]
        let required: [String]
        // Document-edit arguments are copied from the tool's own schema so
        // the compact contract can't drift from what the tool accepts.
        // `operations` comes through on every route: `/workspace` documents
        // are edited in place through the share (`editDocumentInWorkspaceShare`).
        // Other full-schema arguments (`file_read` `mode`) stay host-only.
        // In code-only workspaces (`codeOnly == true`), omit Office/PDF schema
        // weight (~950 tokens across file_edit/file_read/file_write) while the
        // backend still accepts them and document/mixed folders keep full specs.
        var fullProperties: [String: JSONValue] = [:]
        if !codeOnly,
            case .object(let schema)? = tool.function.parameters,
            case .object(let props)? = schema["properties"]
        {
            fullProperties = executionMode.usesSandboxTools ? props.filter { $0.key == "operations" } : props
        }
        let editsDocuments = fullProperties["operations"] != nil
        switch tool.function.name {
        case "file_read":
            if codeOnly {
                description =
                    "Read a file or list a directory. Pass additional files in `paths` to read several in one call."
                properties = [
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Relative file or directory path"),
                    ]),
                    "paths": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "maxItems": .number(Double(FileReadTool.maxBatchPaths)),
                        "description": .string(
                            "Optional additional files read in the same call (\(FileReadTool.maxBatchPaths) total)"
                        ),
                    ]),
                    "max_depth": .object([
                        "type": .string("integer"),
                        "description": .string("Optional directory listing depth (default 3)"),
                    ]),
                    "start_line": .object([
                        "type": .string("integer"),
                        "description": .string("Optional first line, 1-indexed"),
                    ]),
                    "end_line": .object([
                        "type": .string("integer"),
                        "description": .string("Optional last line, inclusive"),
                    ]),
                    "tail_lines": .object([
                        "type": .string("integer"),
                        "description": .string("Optional last N lines instead of a range"),
                    ]),
                    "max_chars": .object([
                        "type": .string("integer"),
                        "description": .string("Optional returned-character cap"),
                    ]),
                ]
            } else {
                // One contract on every route: documents and images under the
                // VM's `/workspace` share are served by the same host
                // extractors as a trusted folder (`WorkspaceShareRoute`).
                description =
                    "Read a file or list a directory. Handles source/text, PDF, Word (.docx/.doc/.rtf), "
                    + "PowerPoint (.pptx), Excel (.xlsx preview; `sheet_name`), and images (shown to vision "
                    + "models, OCR text otherwise). Call it on the document itself; do not unzip or convert first. "
                    + "Read several files in one call: the first in `path`, the rest in `paths`."
                    + (executionMode.usesSandboxTools
                        ? " Paths resolve in the VM working folder (`/workspace/...`)." : "")
                properties = [
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Relative file or directory path"),
                    ]),
                    "paths": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "maxItems": .number(Double(FileReadTool.maxBatchPaths)),
                        "description": .string(
                            "Optional more files read with `path` in the same call (\(FileReadTool.maxBatchPaths) total); the other options apply to each"
                        ),
                    ]),
                    "pages": .object([
                        "type": .string("string"),
                        "description": .string("Optional PDF page or range (\"3\", \"3-5\")"),
                    ]),
                    "max_depth": .object([
                        "type": .string("integer"),
                        "description": .string("Optional directory listing depth (default 3)"),
                    ]),
                    "sheet_name": .object([
                        "type": .string("string"),
                        "description": .string("Optional XLSX worksheet name"),
                    ]),
                    "start_line": .object([
                        "type": .string("integer"),
                        "description": .string("Optional first line or XLSX row, 1-indexed"),
                    ]),
                    "end_line": .object([
                        "type": .string("integer"),
                        "description": .string("Optional last line or XLSX row, inclusive"),
                    ]),
                    "tail_lines": .object([
                        "type": .string("integer"),
                        "description": .string("Optional last N lines instead of a range"),
                    ]),
                    "max_chars": .object([
                        "type": .string("integer"),
                        "description": .string("Optional returned-character cap"),
                    ]),
                    "max_rows": .object([
                        "type": .string("integer"),
                        "description": .string("Optional XLSX rows per sheet (default 8, max 50)"),
                    ]),
                    "max_columns": .object([
                        "type": .string("integer"),
                        "description": .string("Optional XLSX columns per row (default 8, max 30)"),
                    ]),
                ]
                if let mode = fullProperties["mode"] {
                    properties["mode"] = mode
                }
            }
            required = ["path"]
        case "file_write":
            if codeOnly {
                description =
                    "Create, overwrite, or append a text or code file; `dry_run` previews without writing."
                properties = [
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Relative file path"),
                    ]),
                    "content": .object([
                        "type": .string("string"),
                        "description": .string("File text (any length)"),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("overwrite"), .string("append")]),
                        "description": .string("Default overwrite; append adds to the end of the file"),
                    ]),
                    "dry_run": .object([
                        "type": .string("boolean"),
                        "description": .string("Preview the diff without writing"),
                    ]),
                ]
            } else {
                description =
                    "Create/overwrite text or code, or generate a document by extension: `.xlsx` from "
                    + "CSV/TSV text or JSON rows, `.docx`/`.pdf` from Markdown or HTML, `.pptx` from Markdown (one "
                    + "slide per heading) — built in, so pass the content directly instead of writing a script or "
                    + "looking for pandoc/reportlab. In .xlsx a cell starting with `=` is a formula (`'=` keeps it as text). "
                    + "To change an existing .docx/.xlsx/.pptx/.pdf use file_edit `operations` (keeps formatting); replacing an "
                    + "existing formatted .xlsx here is refused. Append adds text without replacing the file (text only); dry_run previews. "
                    + "`content` has no length limit; `source_path` renders a document from a text file already in the workspace."
                properties = [
                    "path": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Relative file path; the extension selects text vs. .xlsx/.docx/.pdf/.pptx generation"
                        ),
                    ]),
                    "content": .object([
                        "type": .string("string"),
                        "description": .string(
                            "File text (any length). "
                                + "For .xlsx: CSV/TSV rows or {\"sheets\":[{\"name\",\"rows\"}]}; for .docx/.pdf: Markdown or HTML; for .pptx: Markdown. "
                                + "Omit only when source_path is given"
                        ),
                    ]),
                    "source_path": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Existing text file to take the content from instead of `content` (e.g. render report.docx from report.md)"
                        ),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("overwrite"), .string("append")]),
                        "description": .string(
                            "Default overwrite; append adds content without replacing the file (text files only; documents are regenerated whole)"
                        ),
                    ]),
                    "dry_run": .object([
                        "type": .string("boolean"),
                        "description": .string("Preview the diff or document summary without writing"),
                    ]),
                ]
            }
            required = ["path"]
        case "file_edit":
            if codeOnly {
                description =
                    "Replace text in a UTF-8 file: one unique `old_string`, every occurrence with "
                    + "`replace_all`, or atomic batch `edits`. Small drift (indentation, blank lines, curly quotes) "
                    + "is tolerated when unique; the result reports `match_strategy`."
            } else {
                description =
                    "Replace text in a UTF-8 file: one unique `old_string`, every occurrence with "
                    + "`replace_all`, or several atomic `edits`. Small drift (indentation, blank lines, curly quotes) "
                    + "is tolerated when the match stays unique; the result reports `match_strategy`. "
                    + "A multi-line `old_string` on a .docx matches consecutive paragraphs. "
                    + (editsDocuments
                        ? "Existing .docx/.xlsx/.pptx/.pdf are edited in place with `operations` (keeps formatting; "
                            + "`file_read` with mode \"structure\" lists the numbered parts) — don't regenerate them."
                        : "This route has no in-place document editing; to change an existing document, write the result "
                            + "to a new path with file_write rather than replacing the original.")
            }
            properties = [
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Relative file path"),
                ]),
                "old_string": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Exact text to replace (unique unless replace_all); omit `N|` display prefixes"
                    ),
                ]),
                "new_string": .object([
                    "type": .string("string"),
                    "description": .string("Replacement text"),
                ]),
                "replace_all": .object([
                    "type": .string("boolean"),
                    "description": .string("Replace every occurrence instead of requiring a unique match"),
                ]),
                "edits": .object([
                    "type": .string("array"),
                    "description": .string(
                        "Batch form: [{old_string, new_string}] applied atomically; use instead of top-level old_string/new_string"
                    ),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "old_string": .object(["type": .string("string")]),
                            "new_string": .object(["type": .string("string")]),
                        ]),
                        "required": .array([.string("old_string"), .string("new_string")]),
                    ]),
                ]),
                "dry_run": .object([
                    "type": .string("boolean"),
                    "description": .string("Preview the diff without editing"),
                ]),
            ]
            if let operations = fullProperties["operations"] {
                properties["operations"] = operations
            }
            required = ["path"]
        case "file_copy":
            description =
                "Copy one file to a new path as a raw byte copy (binary-safe: PDFs, images, "
                + ".docx/.xlsx). Tracked and undoable; use it to version a file before editing."
            properties = [
                "source": .object([
                    "type": .string("string"),
                    "description": .string("Relative path of the file to copy"),
                ]),
                "destination": .object([
                    "type": .string("string"),
                    "description": .string("Relative destination path including the filename"),
                ]),
                "overwrite": .object([
                    "type": .string("boolean"),
                    "description": .string("Replace an existing destination (default false)"),
                ]),
            ]
            required = ["source", "destination"]
        case "file_search":
            description =
                codeOnly
                ? "Search file contents (default) or filenames in the working folder. Local files only."
                : "Find which files in the working folder contain a term (default) or match a name. "
                    + "Content search looks inside PDF, Word, PowerPoint, and Excel files too, so use it "
                    + "before opening documents one by one; results carry a line or page/slide/sheet locator. "
                    + "Local files only — not a web search."
            properties = [
                "pattern": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Text or filename pattern. Content search is a case-insensitive substring; "
                            + "regex syntax (`a|b`, `foo\\(`) is retried as a regex when the text finds nothing"
                    ),
                ]),
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Optional relative search root"),
                ]),
                "target": .object([
                    "type": .string("string"),
                    "enum": .array([.string("content"), .string("files")]),
                    "description": .string("Default content; files searches names"),
                ]),
                "file_pattern": .object([
                    "type": .string("string"),
                    "description": .string("Optional filename glob for content search"),
                ]),
                "max_results": .object([
                    "type": .string("integer"),
                    "description": .string("Optional result cap (default 50)"),
                ]),
                "offset": .object([
                    "type": .string("integer"),
                    "description": .string("Skip this many matches; pass the previous `next_offset` to page"),
                ]),
            ]
            required = ["pattern"]
        case "shell_run":
            description =
                "Run a build, test, git, process, network, package-manager, or filesystem command "
                + "in the working folder. Requires approval; omit timeout to run until completion."
            properties = [
                "command": .object([
                    "type": .string("string"),
                    "description": .string("Shell command; do not `cd` to the working folder first"),
                ]),
                "timeout": .object([
                    "type": .string("integer"),
                    "description": .string("Optional idle-output timeout in seconds (1-3600)"),
                ]),
            ]
            if backgroundProcessesEnabled {
                properties["background"] = .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "VM only: run a server/watcher as a tracked background job"
                    ),
                ])
            }
            required = ["command"]
        default:
            return tool
        }
        return Tool(
            type: tool.type,
            function: ToolFunction(
                name: tool.function.name,
                description: description,
                parameters: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object(properties),
                    "required": .array(required.map { .string($0) }),
                ])
            )
        )
    }

    private static func removingProperty(_ property: String, from tool: Tool) -> Tool {
        guard case .object(var schema)? = tool.function.parameters,
            case .object(var properties)? = schema["properties"]
        else { return tool }
        properties.removeValue(forKey: property)
        schema["properties"] = .object(properties)
        return Tool(
            type: tool.type,
            function: ToolFunction(
                name: tool.function.name,
                description: tool.function.description,
                parameters: .object(schema)
            )
        )
    }

    /// Stable order:
    ///   0. Agent-loop tools (`todo`, `complete`, `clarify`, `share_artifact`)
    ///      in fixed order. Pinned at the very top so a model scanning the
    ///      schema sees the loop API first; also keeps the rendered byte
    ///      sequence stable across sends regardless of what plugins or MCP
    ///      providers register later (KV-cache reuse).
    ///   1. Built-in sandbox tools (alphabetical).
    ///   2. Compact capability gateway, followed by legacy compatibility
    ///      aliases when a non-chat surface explicitly includes them.
    ///   3. Everything else, alphabetical.
    @MainActor
    static func canonicalToolOrder(_ tools: [Tool]) -> [Tool] {
        let sandboxNames = ToolRegistry.shared.builtInSandboxToolNamesSnapshot
        let loopIndex = Dictionary(
            uniqueKeysWithValues: ["todo", "complete", "clarify", "share_artifact"]
                .enumerated().map { ($1, $0) }
        )
        let capabilityIndex = Dictionary(
            uniqueKeysWithValues: ["capabilities", "capabilities_discover", "capabilities_load"]
                .enumerated().map { ($1, $0) }
        )

        // Sort key: (bucket, intra-bucket order, name). `Int.max` for
        // alphabetical-only buckets collapses the index dimension to a
        // no-op so the name is the only tiebreaker.
        func sortKey(_ tool: Tool) -> (Int, Int, String) {
            let name = tool.function.name
            if let order = loopIndex[name] { return (0, order, name) }
            if sandboxNames.contains(name) { return (1, .max, name) }
            if let order = capabilityIndex[name] { return (2, order, name) }
            return (3, .max, name)
        }

        return tools.sorted { sortKey($0) < sortKey($1) }
    }

    // MARK: - Factory Methods

    /// Pre-loaded composer for chat mode. Compact is auto-resolved from model/agent.
    /// Captures an `AgentConfigSnapshot` internally and forwards. Use the
    /// snapshot-taking overload below from the compose pipeline so a single
    /// MainActor read services every downstream gate.
    @MainActor
    public static func forChat(
        agentId: UUID,
        executionMode: ExecutionMode,
        model: String? = nil
    ) -> SystemPromptComposer {
        let snapshot = AgentConfigSnapshot.capture(agentId: agentId, modelOverride: model)
        return forChat(snapshot: snapshot, agentId: agentId, executionMode: executionMode)
    }

    /// The explicit persona profile a compose renders under — resolved ONCE
    /// from the snapshot and consulted at every profile-sensitive branch,
    /// replacing implicit `agentId == Agent.defaultId` stacking.
    public enum PromptProfile: String, Sendable {
        /// The Default agent: the standalone Osaurus assistant —
        /// the addendum IS the identity.
        case osaurusAssistant
        /// The Default agent in agent mode: identity and voice, the user's
        /// persona, then the rules (`OrchestratorAgentPromptBuilder`).
        case orchestratorAgent
        /// Any custom agent: its own persona.
        case customAgent

        /// The Architect: its fixed workflow-designer persona.
        case architect

        /// The Configurator in a New Agent chat: drafting one agent.
        case agentCreator

        @MainActor
        static func resolve(snapshot: AgentConfigSnapshot) -> PromptProfile {
            switch snapshot.agentId {
            case Agent.defaultId: return snapshot.isOrchestratorAgent ? .orchestratorAgent : .osaurusAssistant
            case Agent.architectId: return .architect
            case Agent.configuratorId: return .agentCreator
            default: return .customAgent
            }
        }
    }

    /// Snapshot-aware composer factory. Returns just the platform +
    /// persona pair — every other static section (operational directives,
    /// agent loop, sandbox/folder, capability nudge) is appended later by
    /// `appendGatedSections` so the static cross-cutting block can land
    /// between persona and the mode-specific section.
    @MainActor
    public static func forChat(
        snapshot: AgentConfigSnapshot,
        agentId: UUID,
        executionMode: ExecutionMode
    ) -> SystemPromptComposer {
        var composer = SystemPromptComposer()
        // Default-agent system-prompt addendum (Phase C). The
        // configure-agent menu is derived from
        // `ConfigurationDomainRegistry` and prepended to the user's
        // own persona so the addendum sits as a *system role*
        // preamble. Memoized inside the builder so adding it costs
        // a single pointer read per compose. Under `.osaurusAssistant`
        // it is the standalone assistant identity.
        let profile = PromptProfile.resolve(snapshot: snapshot)
        let basePrompt: String
        switch profile {
        case .osaurusAssistant:
            // Preview exposure from durable state (configured pool, bound
            // folder). `finalizeContext` re-renders against the resolved
            // schema when the two disagree (cold model discovery, a target
            // whose model is missing), so the shipped addendum never names
            // a tool the request lacks.
            basePrompt = orchestratorBasePrompt(
                snapshot: snapshot,
                executionMode: executionMode,
                exposure: previewOrchestratorExposure(
                    snapshot: snapshot,
                    executionMode: executionMode
                )
            )
        case .orchestratorAgent:
            basePrompt = orchestratorAgentBasePrompt(
                snapshot: snapshot,
                executionMode: executionMode,
                exposure: OrchestratorAgentPromptBuilder.Exposure(
                    configure: true,
                    delegate: false,
                    clarify: snapshot.clarifyEnabled,
                    gateway: OrchestratorCapabilityExposure.current == .gateway
                )
            )
        case .architect:
            basePrompt = ArchitectSystemPromptBuilder.render(
                displayName: Agent.architectNameOverride,
                instructions: snapshot.systemPrompt
            )
        case .agentCreator:
            basePrompt = ConfiguratorSystemPromptBuilder.renderAgentCreation(
                compact: ContextSizeResolver.resolve(modelId: snapshot.model).prefersCompactPrompt,
                instructions: snapshot.systemPrompt
            )
        case .customAgent:
            basePrompt = snapshot.systemPrompt
        }
        composer.appendBasePrompt(systemPrompt: basePrompt)
        return composer
    }

    /// The Default agent's persona slot: the addendum rendered for the given
    /// exposure, followed by the user's own persona text when set.
    @MainActor
    static func orchestratorBasePrompt(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode,
        exposure: DefaultAgentSystemPromptBuilder.Exposure
    ) -> String {
        let window = ContextSizeResolver.resolve(modelId: snapshot.model)
        let toolsOff = resolveEffectiveToolsOff(
            toolsDisabled: snapshot.toolsDisabled,
            globalToolsDisabled: snapshot.globalToolsDisabled,
            sizeClassDisablesTools: window.sizeClass.disablesTools,
            executionMode: executionMode
        )
        let addendum = DefaultAgentSystemPromptBuilder.render(
            compact: window.prefersCompactPrompt,
            toolsAvailable: !toolsOff,
            exposure: exposure
        )
        let userPersona = snapshot.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return userPersona.isEmpty ? addendum : addendum + "\n\n" + snapshot.systemPrompt
    }

    /// The Default agent's whole base prompt in agent mode.
    @MainActor
    static func orchestratorAgentBasePrompt(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode,
        exposure: OrchestratorAgentPromptBuilder.Exposure
    ) -> String {
        let window = ContextSizeResolver.resolve(modelId: snapshot.model)
        let toolsOff = resolveEffectiveToolsOff(
            toolsDisabled: snapshot.toolsDisabled,
            globalToolsDisabled: snapshot.globalToolsDisabled,
            sizeClassDisablesTools: window.sizeClass.disablesTools,
            executionMode: executionMode
        )
        return OrchestratorAgentPromptBuilder.render(
            name: Agent.defaultAgentNameOverride ?? "Osaurus",
            persona: snapshot.systemPrompt,
            toolsAvailable: !toolsOff,
            exposure: exposure,
            capabilityIndex: exposure.gateway ? CapabilityIndexStore.snapshot().renderedLines : nil,
            notes: exposure.notes ? CapabilityIndexStore.notes() : nil
        )
    }

    /// Synchronous exposure estimate for the Default agent, from the same
    /// inputs `resolveTools` uses and the execution-mode folder gate.
    /// `reconcileOrchestratorAddendum` closes any gap with the schema.
    @MainActor
    static func previewOrchestratorExposure(
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode
    ) -> DefaultAgentSystemPromptBuilder.Exposure {
        DefaultAgentSystemPromptBuilder.Exposure(
            folderBound: orchestratorFolderBound(executionMode),
            runWorkflowAvailable: snapshot.hasOrchestratorWorkflows,
            ownFolderAgents: snapshot.orchestratorTeam.ownFolderAgents
        )
    }

    static func orchestratorFolderBound(_ executionMode: ExecutionMode) -> Bool {
        executionMode.usesHostFolderTools || executionMode.usesSandboxTools
    }

    /// After the request schema is final, re-render the Default agent's
    /// persona slot from the ACTUAL tool names when the preview exposure
    /// guessed wrong. A no-op (byte-identical) on the common path, so the
    /// KV prefix is unaffected; when it fires, the prompt now agrees with
    /// the `tools[]` array instead of advertising `run_workflow` /
    /// `file_read` the request would refuse.
    @MainActor
    static func reconcileOrchestratorAddendum(
        composer: inout SystemPromptComposer,
        snapshot: AgentConfigSnapshot,
        executionMode: ExecutionMode,
        toolset: ResolvedToolset
    ) {
        let profile = PromptProfile.resolve(snapshot: snapshot)
        if profile == .orchestratorAgent {
            let basePrompt = orchestratorAgentBasePrompt(
                snapshot: snapshot,
                executionMode: executionMode,
                exposure: .from(toolNames: Set(toolset.tools.map(\.function.name)))
            )
            composer.replacePersona(systemPrompt: basePrompt)
            return
        }
        guard profile == .osaurusAssistant else { return }
        let names = Set(toolset.tools.map(\.function.name))
        let actual = DefaultAgentSystemPromptBuilder.Exposure.from(
            toolNames: names,
            folderBound: orchestratorFolderBound(executionMode),
            ownFolderAgents: snapshot.orchestratorTeam.ownFolderAgents
        )
        let basePrompt = orchestratorBasePrompt(
            snapshot: snapshot,
            executionMode: executionMode,
            exposure: actual
        )
        composer.replacePersona(systemPrompt: basePrompt)
    }

    // MARK: - Message Array Helpers

    /// Prepend a memory snippet to the latest user message instead of
    /// stuffing it into the system prompt. This keeps the system message
    /// byte-stable across turns (so the MLX paged KV cache can reuse the
    /// entire conversation prefix) and confines memory churn to the volatile
    /// user-message suffix. No-op when `memorySection` is nil/blank, no user
    /// message exists, or the latest user message is multimodal (we leave
    /// `contentParts`-bearing messages alone to avoid silently dropping
    /// images).
    static func injectMemoryPrefix(
        _ memorySection: String?,
        into messages: inout [ChatMessage]
    ) {
        guard let memorySection,
            case let trimmed = memorySection.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            let idx = messages.lastIndex(where: { $0.role == "user" })
        else { return }

        let existing = messages[idx]
        guard existing.contentParts == nil else { return }

        let original = existing.content ?? ""
        let prefixed = "[Memory]\n\(trimmed)\n[/Memory]\n\n\(original)"
        messages[idx] = ChatMessage(
            role: existing.role,
            content: prefixed,
            tool_calls: existing.tool_calls,
            tool_call_id: existing.tool_call_id
        )
    }

    /// Render the memory + screen/automation-context blocks exactly as the per-turn
    /// injectors (`injectMemoryPrefix` + `injectScreenContextPrefix`) would
    /// prepend it to a non-empty user message, INCLUDING the trailing
    /// separator — so `prefix + originalContent` reproduces the legacy
    /// injected bytes. Callers freeze this string per user turn (chat) or
    /// per session ledger entry (HTTP/plugin) so that once a turn has been
    /// sent with an injected prefix, every later request replays the same
    /// bytes and the paged KV cache can reuse the whole prior exchange.
    /// Returns nil when both inputs are nil/blank.
    static func composeInjectedUserPrefix(
        memorySection: String?,
        screenContext: String?,
        timeContext: String? = nil
    ) -> String? {
        var prefix = ""
        let hasTimeContext =
            timeContext.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        if var memorySection {
            // Two clocks in one turn disagree in format; `[Current Time]` wins.
            if hasTimeContext {
                memorySection = MemoryContextAssembler.removingCurrentDateLine(memorySection)
            }
            let trimmed = memorySection.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { prefix = "[Memory]\n\(trimmed)\n[/Memory]\n\n" }
        }
        if let screenContext {
            let trimmed = screenContext.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { prefix = "\(trimmed)\n\n" + prefix }
        }
        // Time rides LAST, right against the user's text: it is the most
        // volatile block, and keeping it at the tail means the stabler
        // screen/memory bytes stay adjacent to the shared static
        // prefix — a fresh chat whose earlier blocks match a previous
        // session's prefill diverges only here, not at byte 0 of the turn.
        if let timeContext {
            let trimmed = timeContext.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { prefix += "\(trimmed)\n\n" }
        }
        return prefix.isEmpty ? nil : prefix
    }

    /// Session-stable memory injection for surfaces whose history is owned
    /// by the CALLER (HTTP `/agents/{id}/run`, plugin host): the client
    /// resends clean history each request, so a prefix injected into the
    /// latest user message on request N silently vanishes from request
    /// N+1's history and the local paged-KV prefix diverges at that message
    /// (the whole last exchange re-prefills). This helper makes the
    /// injected bytes sticky:
    ///   1. re-applies previously recorded prefixes (`frozen`, keyed by
    ///      content-hash + occurrence of the ORIGINAL user message) to
    ///      matching history user messages, and
    ///   2. injects this request's `memorySection` into the latest user
    ///      message — unless that message already has a recorded prefix
    ///      (identical retry), in which case the recorded bytes win.
    /// Returns the (key, prefix) recorded for the latest user message so
    /// the caller can persist it into the session ledger; nil when nothing
    /// new was injected. Multimodal (`contentParts`) messages are skipped,
    /// matching `injectMemoryPrefix`.
    static func applyFrozenMemoryPrefixes(
        memorySection: String?,
        frozen: [String: String],
        timeContext: String? = nil,
        into messages: inout [ChatMessage]
    ) -> (key: String, prefix: String)? {
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == "user" }) else { return nil }
        let keys = frozenPrefixKeys(for: messages)

        func prepend(_ prefix: String, at idx: Int) {
            let existing = messages[idx]
            guard existing.contentParts == nil else { return }
            messages[idx] = ChatMessage(
                role: existing.role,
                content: prefix + (existing.content ?? ""),
                tool_calls: existing.tool_calls,
                tool_call_id: existing.tool_call_id
            )
        }

        // History user messages: replay the exact bytes they were sent with.
        for (idx, key) in keys where idx != lastUserIdx {
            if let prefix = frozen[key] { prepend(prefix, at: idx) }
        }

        guard let lastKey = keys[lastUserIdx] else { return nil }
        if let recorded = frozen[lastKey] {
            // Identical retry of the same latest message — byte stability
            // beats fresher memory.
            prepend(recorded, at: lastUserIdx)
            return nil
        }
        guard messages[lastUserIdx].contentParts == nil,
            let prefix = composeInjectedUserPrefix(
                memorySection: memorySection,
                screenContext: nil,
                timeContext: timeContext
            )
        else { return nil }
        prepend(prefix, at: lastUserIdx)
        return (key: lastKey, prefix: prefix)
    }

    /// Stable ledger keys for every user message in the array:
    /// FNV-1a hash of the ORIGINAL content plus an occurrence ordinal, so
    /// duplicate texts ("yes", "continue") map to distinct entries while
    /// remaining deterministic for a client that resends identical history.
    private static func frozenPrefixKeys(for messages: [ChatMessage]) -> [Int: String] {
        var occurrence: [String: Int] = [:]
        var keys: [Int: String] = [:]
        for (idx, msg) in messages.enumerated() where msg.role == "user" {
            let hash = fnv1aHex(msg.content ?? "")
            let ordinal = occurrence[hash, default: 0]
            occurrence[hash] = ordinal + 1
            keys[idx] = "\(hash)#\(ordinal)"
        }
        return keys
    }

    /// Deterministic FNV-1a 64-bit over UTF-8 bytes (matches the hashing
    /// style used by `CompactionWatermark` for message identities).
    private static func fnv1aHex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Prepend a frozen screen-context block (already rendered by
    /// `ScreenContextSnapshot.render()`, tags and all) to the latest user
    /// message. Placed on the user turn — not the system prompt — for two
    /// reasons that mirror `injectMemoryPrefix`:
    ///   1. the system prefix stays byte-stable so the paged KV cache reuses
    ///      the conversation prefix, and
    ///   2. the Privacy Filter always scans the latest user turn
    ///      (`latestUserTurnStart`) and skips `system`, so riding on the
    ///      user message is what actually routes the snapshot through PII
    ///      scrubbing before a cloud send.
    /// No-op when the block is nil/blank, no user message exists, or the
    /// latest user message is multimodal (we leave `contentParts`-bearing
    /// messages alone to avoid silently dropping images).
    static func injectScreenContextPrefix(
        _ block: String?,
        into messages: inout [ChatMessage]
    ) {
        guard let block,
            case let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            let idx = messages.lastIndex(where: { $0.role == "user" })
        else { return }

        let existing = messages[idx]
        guard existing.contentParts == nil else { return }

        let original = existing.content ?? ""
        let prefixed = original.isEmpty ? trimmed : "\(trimmed)\n\n\(original)"
        messages[idx] = ChatMessage(
            role: existing.role,
            content: prefixed,
            tool_calls: existing.tool_calls,
            tool_call_id: existing.tool_call_id
        )
    }

    /// Merge `content` into the message list's system role. When `prepend`
    /// is true the content lands at the top of an existing system message;
    /// false appends to the bottom. With no existing system message, a new
    /// one is inserted at index 0 in either case.
    ///
    /// The `prepend` parameter exists to support both call shapes:
    ///   - `injectSystemContent` (prepend=true) — used by the HTTP path
    ///     to land the agent's composed prompt ahead of any caller-
    ///     supplied system content.
    ///   - `appendSystemContent` (prepend=false) — used by `PluginHostAPI`
    ///     to tack plugin-instructions and the dynamic skills section
    ///     onto the END of the system block so they read as additions
    ///     to the (already-composed) base prompt rather than overrides.
    static func mergeSystemContent(
        _ content: String,
        into messages: inout [ChatMessage],
        prepend: Bool
    ) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = messages.firstIndex(where: { $0.role == "system" }),
            let existing = messages[idx].content, !existing.isEmpty
        {
            let combined = prepend ? trimmed + "\n\n" + existing : existing + "\n\n" + trimmed
            messages[idx] = ChatMessage(role: "system", content: combined)
        } else {
            messages.insert(ChatMessage(role: "system", content: trimmed), at: 0)
        }
    }

    /// Prepend system content. Used by the HTTP enrichment path so the
    /// agent's composed system prompt lands ahead of any caller-supplied
    /// system message.
    static func injectSystemContent(_ content: String, into messages: inout [ChatMessage]) {
        mergeSystemContent(content, into: &messages, prepend: true)
    }

    /// Append system content. Used by `PluginHostAPI` to tack plugin
    /// instructions and dynamic skill sections onto the end of the
    /// composed system message — they read as additions to the base
    /// prompt rather than overriding it. Two live callers in
    /// `PluginHostAPI.prepareInference`; do not delete without
    /// migrating those.
    static func appendSystemContent(_ content: String, into messages: inout [ChatMessage]) {
        mergeSystemContent(content, into: &messages, prepend: false)
    }
}
