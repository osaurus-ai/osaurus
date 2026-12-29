//
//  AgentManager.swift
//  osaurus
//
//  Manages agent lifecycle - loading, saving, switching, and notifications
//

import Combine
import Foundation
import LocalAuthentication
import SwiftUI

/// Notification posted when the active agent changes or an agent is updated
extension Notification.Name {
    static let activeAgentChanged = Notification.Name("activeAgentChanged")
    /// Posted when the agent NEW chats open with (`new_chat_agent`) changes.
    static let newChatAgentChanged = Notification.Name("newChatAgentChanged")
    static let agentUpdated = Notification.Name("agentUpdated")
    /// Posted when an agent's sandbox setting turns on. `object` is the
    /// agent's UUID. Each live chat of that agent drops its host folder,
    /// after any run working in it ends.
    static let agentSandboxEnabled = Notification.Name("agentSandboxEnabled")
    /// Posted from `AgentManager.add(_:)` after the new agent is persisted
    /// and an address has been assigned (best effort). `userInfo["agentId"]`
    /// is the new agent's UUID. Subscribed by `PluginManager` so plugins
    /// receive an initial config + tunnel-URL push for the new agent
    /// (otherwise plugins only see the agent on the next force-reload).
    static let agentAdded = Notification.Name("agentAdded")
    /// Posted from `AgentManager.delete(id:)` after the agent record is
    /// removed. `userInfo["agentId"]` is the deleted agent's UUID.
    /// Subscribed by `PluginManager` to push `tunnel_url=""` so plugins
    /// like Telegram can deregister webhooks.
    static let agentRemoved = Notification.Name("agentRemoved")
    /// Posted by notification-tap handlers (and any future deep-link
    /// router) to drive `AgentsView` and `AgentDetailView` to a
    /// specific agent + tab + optional focused entity (e.g. saved
    /// view name, run id). userInfo keys: `agentId: UUID` (required),
    /// `tab: String?` (matches a `DetailTab.rawValue`), `viewRef:
    /// String?` (saved-view name to highlight on the Views tab).
    static let agentDetailDeeplink = Notification.Name("agentDetailDeeplink")
    /// Edge-triggered by `AgentDatabase.enforceStorageQuotaUnlocked`
    /// when the per-agent DB file crosses `storageWarnPercent` of
    /// its `storageBytesLimit`. `AgentManager` observes this and
    /// posts a rate-limited user-facing UNNotification + flips a
    /// `@Published` flag the Schema/Data tab headers read for the
    /// badge UI. userInfo: `agentId: UUID`, `usedBytes: Int`,
    /// `limitBytes: Int`, `percent: Int`.
    static let agentStorageWarn = Notification.Name("agentStorageWarn")
}

public struct AgentDeleteResult: Sendable {
    public let deleted: Bool
    public let sandboxCleanupNotice: SandboxCleanupNotice?
}

/// Manages all agents and the currently active agent
@MainActor
public final class AgentManager: ObservableObject {
    public static let shared = AgentManager()

    /// All available agents (built-in + custom)
    @Published public private(set) var agents: [Agent] = [] {
        didSet {
            rebuildAgentIndex()
            // Avatars are added and removed alongside agent edits, so this is
            // the moment the cached existence probes can become wrong.
            AvatarExistenceCache.shared.invalidateAll()
            syncIdentityRegistry()
            Self.refreshAgentNameCache(agents)
        }
    }

    // MARK: - Nonisolated name lookup (activity log attribution)

    /// `id -> name` mirror readable off the main actor. The Insights
    /// emitters run on detached producer tasks and need a display name for
    /// the agent that drove a request without hopping to main.
    private nonisolated(unsafe) static var agentNameCache: [UUID: String] = [:]
    private nonisolated static let agentNameLock = NSLock()

    private nonisolated static func refreshAgentNameCache(_ agents: [Agent]) {
        let snapshot = Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        agentNameLock.lock()
        agentNameCache = snapshot
        agentNameLock.unlock()
    }

    /// Display name for an agent id, or nil when unknown. Safe from any thread.
    public nonisolated static func agentDisplayName(for id: UUID) -> String? {
        agentNameLock.lock()
        defer { agentNameLock.unlock() }
        return agentNameCache[id]
    }

    /// `id -> agents` offset, so `agent(for:)` is a dictionary hit.
    ///
    /// The lookup was a linear scan, and the SwiftUI composer and sidebar call
    /// it several times per render through `effectiveModel`,
    /// `effectiveMaxTokens` and `effectiveCapabilities` — it showed up as the
    /// leaf of main-thread hang samples on installs with many agents. The
    /// index cannot go stale: `agents` is `private(set)` and every mutation
    /// runs this `didSet`.
    private var agentIndex: [UUID: Int] = [:]

    private func rebuildAgentIndex() {
        agentIndex = Dictionary(
            agents.enumerated().map { ($0.element.id, $0.offset) },
            // Duplicate ids should not exist; if one slips through, keep the
            // first, matching the old `first(where:)` behaviour exactly.
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Spawn authority changes can race asynchronous approval, provider
    /// resolution, and admission waits. Keep semantic per-agent generations
    /// rather than relying on final-value equality: an edit followed by a
    /// restore must still invalidate work prepared through the transient
    /// authority. Presentation-only fields are absent from these projections.
    private var observedSpawnAuthorityAgentIDs: Set<UUID> = []
    private var cachedSpawnLauncherAuthorities:
        [UUID: SpawnCustomLauncherAgentAuthority] = [:]
    private var cachedSpawnPermissions:
        [UUID: SubagentPermissionPolicy] = [:]
    private var cachedSpawnTargetAuthorities:
        [UUID: SpawnTargetAuthority] = [:]
    private var spawnLauncherAuthorityRevisions: [UUID: UInt64] = [:]
    private var spawnPermissionAuthorityRevisions: [UUID: UInt64] = [:]
    private var spawnTargetAuthorityRevisions: [UUID: UInt64] = [:]

    /// Mirror the current agents' crypto addresses / key indices into the
    /// thread-safe `AgentIdentityRegistry` so the off-main `APIKeyValidator`
    /// builder can accept agent-scoped tokens (e.g. keys minted by `/pair-invite`).
    private func syncIdentityRegistry() {
        var addresses: Set<String> = []
        var indices: Set<UInt32> = []
        var addressByAgentId: [UUID: String] = [:]
        for agent in agents {
            if let addr = agent.agentAddress {
                addresses.insert(addr)
                addressByAgentId[agent.id] = addr
            }
            if let idx = agent.agentIndex { indices.insert(idx) }
        }
        AgentIdentityRegistry.shared.update(
            addresses: addresses,
            indices: indices,
            addressByAgentId: addressByAgentId
        )
        // The set of accepted agent audiences changed; let the live server
        // rebuild its validator so keys for new agents validate immediately.
        APIKeyValidatorEpoch.shared.bump()
    }

    /// The agent in the FOREGROUND chat window — moved by the chat picker,
    /// `/agent`, and `ChatWindowState.switchAgent`. Sandbox tool registration,
    /// MCP probes and plugin hosts key on it as "the agent the user is
    /// looking at". It is NOT what a brand-new chat opens with; that is
    /// `newChatAgentId`.
    @Published public private(set) var activeAgentId: UUID = Agent.defaultId

    /// The currently active agent
    public var activeAgent: Agent {
        agents.first { $0.id == activeAgentId } ?? Agent.default
    }

    /// The agent NEW chats open with (a new window, the menu-bar chat, the
    /// "Ask Osaurus" App Intent). Defaults to the Orchestrator and changes
    /// ONLY through an explicit `new_chat_agent` apply / `setNewChatAgent`:
    /// browsing to a custom agent's chat (`switchAgent`) must never re-target
    /// the next chat away from the Orchestrator, which is what happened while
    /// this and `activeAgentId` were one value.
    @Published public private(set) var newChatAgentId: UUID = Agent.defaultId

    /// The agent NEW chats open with.
    public var newChatAgent: Agent {
        agents.first { $0.id == newChatAgentId } ?? Agent.default
    }

    /// Agents currently flagged as "approaching their storage
    /// quota" (≥ `storageWarnPercent` of `storageBytesLimit`). Driven
    /// off `.agentStorageWarn` notifications fired by
    /// `AgentDatabase`. Read by the Schema/Data tab headers for a
    /// "approaching quota" badge (spec §11.2). Stays sticky until the
    /// agent's data is wiped or the database resets the latch on a
    /// subsequent mutation when usage drops back below threshold.
    @Published public private(set) var storageWarningAgentIds: Set<UUID> = []

    /// Last wall-clock moment we posted a user-visible storage
    /// warning UNNotification for each agent. The spec asks for
    /// "rate-limit notifications to one per agent per 24h so
    /// repeated writes don't spam." Kept in-memory only — relaunch
    /// resets the throttle, which we accept because relaunching
    /// itself is rare enough that the user wants to see the warning
    /// again in the next session if they're still near quota.
    private var lastStorageWarningAt: [UUID: Date] = [:]
    private static let storageWarningCooldown: TimeInterval = 24 * 60 * 60

    /// `UserDefaults` key for the persisted snapshot of every tool name the
    /// registry has ever reported via `.toolsListChanged`. Used by the
    /// observer to tell *brand-new* tools apart from ones the user has
    /// explicitly disabled (both look "absent from the agent's allowlist"
    /// otherwise).
    private static let knownToolNamesKey = "AgentManager.knownToolNames.v1"

    private init() {
        refresh()
        // Not inline: the migration's saves notify observers and schedule
        // work that read `AgentManager.shared`, which is still mid-
        // initialization here (a recursive dispatch_once traps).
        Task { @MainActor [weak self] in
            self?.migrateClaudeCodeModelsToHarness()
            self?.reassignDuplicateAddressesInBackground()
        }

        // Load saved active agent
        if let savedId = loadActiveAgentId() {
            // Verify agent still exists
            if agents.contains(where: { $0.id == savedId }) {
                activeAgentId = savedId
            }
        }
        // The new-chat agent is its own persisted choice. Nothing is
        // inferred from `activeAgentId` (that would re-create the "browsed
        // to a custom agent → every new chat opens there" behavior); an
        // install that never applied `new_chat_agent` opens on the
        // Orchestrator.
        if let savedId = loadNewChatAgentId(), agents.contains(where: { $0.id == savedId }) {
            newChatAgentId = savedId
        }

        // Auto-grow per-agent enabled tool sets when new tools register so users
        // who explicitly seeded their picker don't silently lose access to a freshly
        // installed plugin's capabilities. Skipped for un-seeded (nil) agents which
        // still fall back to the global registry — see `effectiveEnabledToolNames`.
        //
        // We only grow with names that are *new* relative to the persisted registry
        // snapshot. On the first observation after this fix shipped the snapshot is
        // nil, so the diff is empty and we just seed — that protects upgraded users
        // from having their existing disables clobbered.
        NotificationCenter.default.addObserver(
            forName: .toolsListChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.growNewlyDiscoveredCapabilities(
                    live: Set(ToolRegistry.shared.listDynamicTools().map(\.name)),
                    key: Self.knownToolNamesKey,
                    grow: self.growEnabledToolNames
                )
            }
        }

        // Storage soft-warning router. The DB layer is non-isolated;
        // it edge-triggers `.agentStorageWarn` from whatever queue
        // the mutating transaction ran on. We hop to MainActor here
        // so the rate-limit bookkeeping and `@Published` flag mutation
        // run on a stable actor. The userInfo dict is copied into
        // local primitives before the hop so we never send the
        // `Notification` value itself across the isolation boundary.
        NotificationCenter.default.addObserver(
            forName: .agentStorageWarn,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                let agentId = info["agentId"] as? UUID
            else { return }
            let percent = (info["percent"] as? Int) ?? 0
            let usedBytes = (info["usedBytes"] as? Int) ?? 0
            let limitBytes = (info["limitBytes"] as? Int) ?? 0
            Task { @MainActor in
                self?.handleStorageWarning(
                    agentId: agentId,
                    percent: percent,
                    usedBytes: usedBytes,
                    limitBytes: limitBytes
                )
            }
        }
    }

    @MainActor
    private func handleStorageWarning(
        agentId: UUID,
        percent: Int,
        usedBytes: Int,
        limitBytes: Int
    ) {

        if !storageWarningAgentIds.contains(agentId) {
            storageWarningAgentIds.insert(agentId)
        }

        // Rate-limit the user-facing notification to one per agent
        // per `storageWarningCooldown`. The published badge stays
        // sticky regardless so the UI stays informative even when
        // the toast doesn't refire.
        let now = Date()
        if let last = lastStorageWarningAt[agentId],
            now.timeIntervalSince(last) < Self.storageWarningCooldown
        {
            return
        }
        lastStorageWarningAt[agentId] = now

        let name = agent(for: agentId)?.name ?? "Agent"
        let usedMB = Double(usedBytes) / 1_048_576.0
        let limitMB = Double(limitBytes) / 1_048_576.0
        let body = String(
            format: "%@ has used %d%% of its storage quota (%.1f / %.1f MB).",
            name,
            percent,
            usedMB,
            limitMB
        )
        NotificationService.shared.postAgentEvent(
            agentId: agentId,
            agentName: name,
            title: "Storage \(percent)% full",
            body: body,
            viewRef: nil
        )
    }

    // MARK: - Public API

    /// Reload agents from disk
    public func refresh() {
        let loaded = AgentStore.loadAll()
        let liveIDs = Set(loaded.map(\.id))
        let migrated = loaded.map { agent -> Agent in
            guard !agent.isBuiltIn else { return agent }
            var updated = agent
            if !agent.settings.legacySpawnableAgentNames.isEmpty {
                updated.settings = agent.settings.migratingLegacySpawnableAgents(using: loaded)
            }
            // Stale allow-list entries (deleted agents) are dropped on every
            // load so no launcher can advertise a target that cannot resolve.
            updated.settings.spawnableAgentIDs = updated.settings.spawnableAgentIDs.filter {
                liveIDs.contains($0)
            }
            if let avatar = agent.avatar, let stock = AgentMascot.retiredIDs[avatar] {
                updated.avatar = stock.rawValue
            }
            if updated.settings != agent.settings || updated.avatar != agent.avatar {
                AgentStore.save(updated)
            }
            return updated
        }
        installAgentSnapshot(migrated)
        SubagentConfigurationStore.migrateLegacyAgentNames(using: migrated)
        SubagentConfigurationStore.seedSpawnPoolIfNeeded(with: migrated)
        SubagentConfigurationStore.reconcile(with: migrated)
    }

    /// Return one Agent plus the three Spawn-scoped generations from the same
    /// MainActor turn. Callers use this at approval/execution boundaries so a
    /// launcher, permission, or target ABA cannot produce a torn fingerprint.
    func spawnAuthoritySnapshot(for id: UUID) -> SpawnAgentAuthoritySnapshot {
        SpawnAgentAuthoritySnapshot(
            agent: agents.first { $0.id == id },
            revisions: SpawnAgentAuthorityRevisions(
                launcher: spawnLauncherAuthorityRevisions[id] ?? 0,
                permission: spawnPermissionAuthorityRevisions[id] ?? 0,
                target: spawnTargetAuthorityRevisions[id] ?? 0
            )
        )
    }

    /// Install a refreshed agent list and advance only the semantic Spawn axes
    /// that changed. The observed-id set survives deletion, so deleting and
    /// recreating the same UUID is also a revision change instead of an ABA.
    private func installAgentSnapshot(_ updatedAgents: [Agent]) {
        // Match `agent(for:)`'s first-record semantics without assuming a
        // hand-edited store can never contain duplicate UUID records.
        var nextByID: [UUID: Agent] = [:]
        for agent in updatedAgents where nextByID[agent.id] == nil {
            nextByID[agent.id] = agent
        }
        let nextIDs = Set(nextByID.keys)
        let allIDs = observedSpawnAuthorityAgentIDs.union(nextIDs)

        for id in allIDs {
            let nextAgent = nextByID[id]
            let nextLauncher = nextAgent.map(
                SpawnCustomLauncherAgentAuthority.init
            )
            let nextPermission = nextAgent?.settings.subagentPermissions.policy(
                for: SubagentCapabilityRegistry.spawn.id
            )
            let nextTarget = nextAgent.map(SpawnTargetAuthority.init)

            if observedSpawnAuthorityAgentIDs.contains(id) {
                if cachedSpawnLauncherAuthorities[id] != nextLauncher {
                    spawnLauncherAuthorityRevisions[id, default: 0] &+= 1
                }
                if cachedSpawnPermissions[id] != nextPermission {
                    spawnPermissionAuthorityRevisions[id, default: 0] &+= 1
                }
                if cachedSpawnTargetAuthorities[id] != nextTarget {
                    spawnTargetAuthorityRevisions[id, default: 0] &+= 1
                }
            }

            cachedSpawnLauncherAuthorities[id] = nextLauncher
            cachedSpawnPermissions[id] = nextPermission
            cachedSpawnTargetAuthorities[id] = nextTarget
        }

        observedSpawnAuthorityAgentIDs.formUnion(nextIDs)
        let enabledSandbox = Self.agentsWithSandboxTurnedOn(
            from: agents, to: updatedAgents, availability: SandboxManager.State.shared.availability)
        agents = updatedAgents
        // A host folder and the VM are mutually exclusive. The rule is
        // applied where the setting changes (any save, reload or sync lands
        // here), not by whichever view happens to observe it.
        for id in enabledSandbox {
            NotificationCenter.default.post(name: .agentSandboxEnabled, object: id)
        }
    }

    /// Agents present in both lists whose effective sandbox went off → on.
    static func agentsWithSandboxTurnedOn(
        from previous: [Agent], to next: [Agent], availability: SandboxAvailability
    ) -> [UUID] {
        var wasEnabled: [UUID: Bool] = [:]
        for agent in previous where wasEnabled[agent.id] == nil {
            wasEnabled[agent.id] = resolvedAutonomousExec(for: agent, availability: availability)?.enabled == true
        }
        var seen: Set<UUID> = []
        return next.compactMap { agent in
            guard seen.insert(agent.id).inserted, wasEnabled[agent.id] == false,
                resolvedAutonomousExec(for: agent, availability: availability)?.enabled == true
            else { return nil }
            return agent.id
        }
    }

    /// Set the active agent
    public func setActiveAgent(_ id: UUID) {
        // Verify agent exists, fallback to default if not
        let targetId = agents.contains(where: { $0.id == id }) ? id : Agent.defaultId

        if activeAgentId != targetId {
            activeAgentId = targetId
            saveActiveAgentId(targetId)
            NotificationCenter.default.post(name: .activeAgentChanged, object: nil)
        }
    }

    /// Set the agent NEW chats open with (`new_chat_agent`). Falls back to
    /// the Orchestrator when the agent does not exist.
    public func setNewChatAgent(_ id: UUID) {
        let targetId = agents.contains(where: { $0.id == id }) ? id : Agent.defaultId
        guard newChatAgentId != targetId else { return }
        newChatAgentId = targetId
        saveNewChatAgentId(targetId)
        NotificationCenter.default.post(name: .newChatAgentChanged, object: nil)
    }

    /// Create a new agent
    @discardableResult
    public func create(
        name: String,
        description: String = "",
        systemPrompt: String = "",
        defaultModel: String? = nil,
        temperature: Float? = nil,
        maxTokens: Int? = nil
    ) -> Agent {
        let agent = Self.newCustomAgentRecord(
            name: name,
            description: AgentDescriptionPolicy.normalized(description),
            systemPrompt: systemPrompt,
            defaultModel: defaultModel,
            temperature: temperature,
            maxTokens: maxTokens
        )
        add(agent)
        return agent
    }

    /// Shared seed for every newly authored custom agent, including the
    /// regular create flow and onboarding. Keeping sandbox policy here avoids
    /// one entry point silently drifting back to an unconfigured record.
    static func newCustomAgentRecord(
        name: String,
        description: String = "",
        systemPrompt: String = "",
        defaultModel: String? = nil,
        temperature: Float? = nil,
        maxTokens: Int? = nil,
        now: Date = Date()
    ) -> Agent {
        Agent(
            id: UUID(),
            name: name,
            description: description,
            systemPrompt: systemPrompt,
            defaultModel: defaultModel,
            temperature: temperature,
            maxTokens: maxTokens,
            isBuiltIn: false,
            createdAt: now,
            updatedAt: now,
            autonomousExec: Self.sandboxDefaultAutonomousExec
        )
    }

    /// Creates an agent from the paired phone (`POST /agents`) with every
    /// capability off; see `phoneAgentRecord`.
    public func createFromPhone(
        name: String,
        description: String = "",
        systemPrompt: String = "",
        defaultModel: String? = nil
    ) -> Agent {
        let agent = Self.phoneAgentRecord(
            name: name,
            description: AgentDescriptionPolicy.normalized(description),
            systemPrompt: systemPrompt,
            defaultModel: defaultModel
        )
        add(agent)
        return agent
    }

    /// A custom agent made on the phone. Nothing starts on (tools, web
    /// search, memory, the sandbox): each is a deliberate switch the user
    /// turns on afterwards, from the Mac's agent settings or from the
    /// phone's (`PATCH /agents/{id}`, which only arrives over the Secure
    /// Channel), never a default that comes with typing a name. The
    /// Orchestrator and the Mac's own create flow keep the usual defaults.
    static func phoneAgentRecord(
        name: String,
        description: String = "",
        systemPrompt: String = "",
        defaultModel: String? = nil,
        now: Date = Date()
    ) -> Agent {
        var agent = newCustomAgentRecord(
            name: name,
            description: description,
            systemPrompt: systemPrompt,
            defaultModel: defaultModel,
            now: now
        )
        agent.toolsEnabled = false
        agent.memoryEnabled = false
        // An explicit opt-out: nil would resolve to on where the sandbox runs.
        agent.autonomousExec = AutonomousExecConfig(enabled: false)
        agent.settings.webSearchEnabled = false
        agent.settings.screenContextEnabled = false
        return agent
    }

    /// Build the record used by the Agents UI's duplicate action.
    ///
    /// `autonomousExec` is copied verbatim rather than re-seeded from the
    /// default-on policy: `nil` remains unconfigured/default-on, while an
    /// explicit `enabled: false` remains an opt-out on the duplicate.
    static func duplicateRecord(
        from agent: Agent,
        name: String,
        now: Date = Date()
    ) -> Agent {
        Agent(
            id: UUID(),
            name: name,
            description: agent.description,
            generatedDescription: agent.generatedDescription,
            generatedDescriptionPromptHash: agent.generatedDescriptionPromptHash,
            systemPrompt: agent.systemPrompt,
            defaultModel: agent.defaultModel,
            modelLocked: agent.modelLocked,
            lastUsedModel: agent.lastUsedModel,
            temperature: agent.temperature,
            maxTokens: agent.maxTokens,
            generationSettings: agent.generationSettings,
            chatQuickActions: agent.chatQuickActions,
            chatQuickActionsHidden: agent.chatQuickActionsHidden,
            chatGreeting: agent.chatGreeting,
            chatSubtitle: agent.chatSubtitle,
            isBuiltIn: false,
            createdAt: now,
            updatedAt: now,
            autonomousExec: agent.autonomousExec,
            claudeCode: agent.claudeCode,
            runtime: agent.runtime,
            pluginInstructions: agent.pluginInstructions,
            // Capability configuration is part of what "duplicate" means: a
            // MANUAL agent's copy used to come back AUTO with the whole
            // registry, and every grant (memory, tools, knowledge, web…)
            // reset to the defaults. The fields were added after the copy
            // list was written and never joined it.
            toolSelectionMode: agent.toolSelectionMode,
            manualToolNames: agent.manualToolNames,
            skillNames: agent.skillNames,
            toolsEnabled: agent.toolsEnabled,
            memoryEnabled: agent.memoryEnabled,
            avatar: agent.avatar,
            autoSpeak: agent.autoSpeak,
            ttsVoice: agent.ttsVoice,
            settings: agent.settings,
            // A copy of a template-made agent is still that template's kin.
            sourceTemplateName: agent.sourceTemplateName
        )
    }

    /// Whether a custom agent already uses `name`, ignoring case and
    /// surrounding whitespace. New Agent cannot create a second one.
    func isCustomAgentNameTaken(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return agents.contains {
            !$0.isBuiltIn
                && $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// Save a pre-built agent, refresh the list, and assign a cryptographic address.
    public func add(_ agent: Agent, telemetryOrigin: String? = nil) {
        AgentStore.save(agent)
        refresh()
        registerInDefaultSpawnPool(agent)
        // KPI: a user-created agent, plus how many agents the install now
        // has (`refresh()` above already picked up the new record). No name
        // or configuration. Built-in agents are seeded by the app, not
        // created by the user.
        if !agent.isBuiltIn {
            FeatureTelemetry.agentCreated(
                numberOfAgents: agents.count,
                origin: telemetryOrigin ?? TelemetryContext.agentCreationOrigin ?? "user"
            )
        }
        assignAddressInBackground(to: agent)
        // Notify subscribers (e.g. PluginManager) so plugins get an
        // initial config / tunnel-URL push for the new agent without
        // needing to wait for the next plugin force-reload.
        NotificationCenter.default.post(
            name: .agentAdded,
            object: nil,
            userInfo: ["agentId": agent.id]
        )
        AgentDescriptionBackfill.shared.scheduleIfNeeded(agent.id)
    }

    /// Restore a preserved legacy agent backup and publish it like a newly
    /// available custom agent. `AgentStore` owns conflict-safe decoding /
    /// re-id behavior; the manager refreshes UI state and gives recovered
    /// conflict copies a fresh address when the local master key is available.
    @discardableResult
    public func restoreRecoverableAgentBackup(at url: URL) throws -> Agent {
        let agent = try AgentStore.restoreRecoverableBackup(at: url)
        refresh()
        if !agent.isBuiltIn {
            try? assignAddress(to: agent)
            let restored = self.agent(for: agent.id) ?? agent
            registerInDefaultSpawnPool(restored)
            NotificationCenter.default.post(
                name: .agentAdded,
                object: nil,
                userInfo: ["agentId": agent.id]
            )
            return restored
        }
        return agent
    }

    /// Custom agents are spawnable by the orchestrator by DEFAULT: every
    /// creation path (create/add, config apply, duplicate, bundle import,
    /// backup restore) appends the new agent to the DEFAULT / main-chat spawn
    /// pool. The user can remove it in Settings → Subagents — a removal
    /// persists because this fires only on creation and the one-time seed
    /// (`spawnPoolSeeded`) never re-runs. Eval/test agents written straight
    /// through `AgentStore.save` intentionally stay out.
    func registerInDefaultSpawnPool(_ agent: Agent) {
        guard !agent.isBuiltIn else { return }
        _ = SubagentConfigurationStore.mutate { config in
            if !config.spawnableAgentIDs.contains(agent.id) {
                config.spawnableAgentIDs.append(agent.id)
            }
        }
        // Same universal creation hook doubles as the first-run setup
        // marker: the agent stays flagged until a readiness check passes
        // or the user finishes the setup checklist (see
        // `SetupStateStore` / `SetupChecker`).
        SetupStateStore.shared.markNeedsSetup(agent.id)
    }

    /// Set or replace the custom avatar image for `agentId`. Writes the bytes
    /// to disk under `agents/avatars/`, updates the agent record, and posts
    /// `.agentUpdated`. Returns true on success.
    @discardableResult
    public func setCustomAvatar(_ data: Data, ext: String, for agentId: UUID) -> Bool {
        guard var agent = AgentStore.load(id: agentId), !agent.isBuiltIn else { return false }
        guard let filename = AgentStore.writeCustomAvatar(data, ext: ext, for: agentId) else {
            return false
        }
        agent.customAvatarFilename = filename
        // Clear mascot id when a custom image is set so the avatar stack
        // resolves unambiguously to the user-provided image.
        agent.avatar = nil
        update(agent)
        return true
    }

    /// Remove any custom avatar for `agentId` and clear the agent record.
    public func clearCustomAvatar(for agentId: UUID) {
        guard var agent = AgentStore.load(id: agentId), !agent.isBuiltIn else { return }
        AgentStore.removeCustomAvatar(for: agentId)
        agent.customAvatarFilename = nil
        update(agent)
    }

    // MARK: - Built-in agent avatars

    /// Built-ins with an editable avatar. Their identity lives in config
    /// stores, not `Agent.json`, so they have their own write path.
    public static func hasEditableBuiltInAvatar(_ agentId: UUID) -> Bool {
        agentId == Agent.defaultId || agentId == Agent.architectId
    }

    /// Picks a bundled mascot for the Orchestrator or Architect and drops
    /// any custom image, so the mascot is what renders. Picking the stock
    /// mascot stores nothing.
    public func setBuiltInMascot(_ mascotId: String, for agentId: UUID) {
        guard Self.hasEditableBuiltInAvatar(agentId) else { return }
        let stock = agentId == Agent.defaultId ? Agent.defaultAgentStockAvatar : Agent.architectStockAvatar
        let avatar = mascotId == stock ? nil : mascotId
        removeBuiltInAvatarFile(for: agentId)
        updateBuiltInIdentity(agentId) { config in
            config.avatar = avatar
            config.customAvatarFilename = nil
        }
    }

    /// Stores `data` as the custom avatar image for the Orchestrator or
    /// Architect. Returns true on success.
    @discardableResult
    public func setBuiltInCustomAvatar(_ data: Data, ext: String, for agentId: UUID) -> Bool {
        guard Self.hasEditableBuiltInAvatar(agentId),
            let filename = AgentStore.writeCustomAvatar(data, ext: ext, for: agentId)
        else { return false }
        updateBuiltInIdentity(agentId) { $0.customAvatarFilename = filename }
        if let url = agent(for: agentId)?.customAvatarURL {
            AvatarImageCache.shared.invalidate(url: url)
        }
        return true
    }

    /// Removes the custom avatar image, back to the chosen mascot.
    public func clearBuiltInCustomAvatar(for agentId: UUID) {
        guard Self.hasEditableBuiltInAvatar(agentId) else { return }
        removeBuiltInAvatarFile(for: agentId)
        updateBuiltInIdentity(agentId) { $0.customAvatarFilename = nil }
    }

    private func removeBuiltInAvatarFile(for agentId: UUID) {
        if let url = agent(for: agentId)?.customAvatarURL {
            AvatarImageCache.shared.invalidate(url: url)
        }
        AgentStore.removeCustomAvatar(for: agentId)
    }

    private func updateBuiltInIdentity(
        _ agentId: UUID,
        _ change: (inout BuiltInAvatarFields) -> Void
    ) {
        if agentId == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            var fields = BuiltInAvatarFields(avatar: config.avatar, customAvatarFilename: config.customAvatarFilename)
            change(&fields)
            config.avatar = fields.avatar
            config.customAvatarFilename = fields.customAvatarFilename
            DefaultAgentConfigurationStore.save(config)
        } else {
            ArchitectConfigurationStore.update { config in
                var fields = BuiltInAvatarFields(
                    avatar: config.avatar, customAvatarFilename: config.customAvatarFilename)
                change(&fields)
                config.avatar = fields.avatar
                config.customAvatarFilename = fields.customAvatarFilename
            }
        }
        refresh()
    }

    private struct BuiltInAvatarFields {
        var avatar: String?
        var customAvatarFilename: String?
    }

    /// Assign sequential `order` values (0...N-1) to custom agents in the
    /// given sequence and refresh once. Built-ins and duplicate IDs are ignored;
    /// any omitted custom agents keep their current relative position after the
    /// requested IDs so every persisted store ends up with one normalized order.
    public func reorder(orderedIds: [UUID]) {
        let customAgents = AgentStore.loadAll().filter { !$0.isBuiltIn }
        var customById: [UUID: Agent] = [:]
        for agent in customAgents where customById[agent.id] == nil {
            customById[agent.id] = agent
        }
        var seen = Set<UUID>()
        var normalizedAgents: [Agent] = []

        for id in orderedIds {
            guard let agent = customById[id], seen.insert(id).inserted else { continue }
            normalizedAgents.append(agent)
        }

        for agent in customAgents where seen.insert(agent.id).inserted {
            normalizedAgents.append(agent)
        }

        for (index, agent) in normalizedAgents.enumerated() {
            guard var agent = AgentStore.load(id: agent.id), !agent.isBuiltIn else { continue }
            guard agent.order != index else { continue }
            agent.order = index
            AgentStore.save(agent)
        }
        refresh()
    }

    /// Update an existing agent
    public func update(_ agent: Agent) {
        guard !agent.isBuiltIn else {
            print("[Osaurus] Cannot update built-in agent")
            return
        }
        let previousModel = self.agent(for: agent.id).flatMap { $0.defaultModel ?? $0.lastUsedModel }
        var updated = agent
        updated.updatedAt = Date()
        // A background summary describes one system prompt. If this save
        // changed the prompt, the summary is stale routing metadata: drop it
        // here so no caller (Configure, declarative apply, tools) can leave
        // it behind; the backfill below regenerates it.
        if updated.generatedDescription != nil,
            updated.generatedDescriptionPromptHash != AgentDescriptionPolicy.promptHash(updated.systemPrompt)
        {
            updated.generatedDescription = nil
            updated.generatedDescriptionPromptHash = nil
        }
        AgentStore.save(updated)
        refresh()
        // Push the storage limit + soft-warn threshold down to any
        // open agent-DB connection (spec §11.2 + §11.3). When the
        // agent's DB hasn't been opened yet the store's cache miss
        // is harmless — both values land on the next open.
        AgentDatabaseStore.shared.setStorageLimit(
            for: agent.id,
            bytes: updated.settings.limits.storageBytesLimit
        )
        AgentDatabaseStore.shared.setStorageWarnPercent(
            for: agent.id,
            percent: updated.settings.limits.storageWarnPercent
        )
        NotificationCenter.default.post(name: .agentUpdated, object: agent.id)
        AgentDescriptionBackfill.shared.scheduleIfNeeded(agent.id)
        if (updated.defaultModel ?? updated.lastUsedModel) != previousModel {
            reconcileReasoningWithModel(for: agent.id)
        }
    }

    /// Derive and assign a cryptographic address for an agent.
    /// No-ops for built-in agents, agents that already have an address, when no
    /// master key exists, or when the master key can't be read non-interactively.
    ///
    /// Agent creation runs from headless / differently-signed processes too (the
    /// eval CLI driving the configuration agent's `agent` create tool, the in-app
    /// HTTP server, CI). The Master Key item lives in the legacy file-based login
    /// Keychain, where reading it from a process whose code signature differs
    /// from the app that created it raises a "wants to use your confidential
    /// information" ACL prompt — and `LAContext.interactionNotAllowed` /
    /// `kSecUseAuthenticationUISkip` do NOT suppress that legacy prompt (it once
    /// hung a headless DefaultAgent run for minutes at 0% CPU). The real headless
    /// protection is the keychain-disable gate: those processes run with
    /// `OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1`, so `MasterKey.exists()` returns
    /// false and we short-circuit before any read. The non-interactive context
    /// below is still correct defense for the data-protection-Keychain path, and
    /// `try?` keeps a read failure best-effort (create the agent without a crypto
    /// address) rather than throwing. The same-signed app reads its own
    /// `kSecAttrAccessibleWhenUnlocked` key without UI, so assignment is unchanged
    /// there.
    /// Off-main variant of `assignAddress(to:)` for the agent-creation path.
    /// `MasterKey.exists()` and the key read are synchronous keychain queries
    /// that block on securityd's mutex — calling them on the main thread has
    /// tripped the watchdog when securityd is contended (e.g. a concurrent
    /// identity setup or iCloud keychain sync). The index is reserved on the
    /// main actor before detaching so two rapid creations can't collide, and
    /// the write-back re-loads the agent and only fills a still-empty address,
    /// so a concurrent `update`/`rotateAddress` can't be clobbered.
    /// Schedule best-effort address assignment without synchronously touching
    /// Keychain on the main actor. Automatic UI/runtime callers must use this
    /// path; `assignAddress(to:)` remains for explicit flows that need a
    /// synchronous result before continuing.
    func assignAddressInBackground(to agent: Agent) {
        guard !agent.isBuiltIn, agent.agentAddress == nil else { return }
        let claims = identityClaims()
        let deviceScope = Self.currentDeviceScope()
        let path = Self.firstUnclaimedPath(indexes: claims.indexes, deviceScope: deviceScope)
        // Park the reservation immediately (address comes later) so another
        // creation in the same window gets the next index.
        if var reserving = self.agent(for: agent.id), reserving.agentIndex == nil {
            reserving.agentIndex = path.index
            reserving.agentDeviceScope = path.deviceScope
            update(reserving)
        }
        let agentId = agent.id
        Task.detached(priority: .userInitiated) {
            guard MasterKey.exists() else { return }
            let context = LAContext()
            context.touchIDAuthenticationAllowableReuseDuration = 300
            context.interactionNotAllowed = true
            guard var masterKeyData = try? MasterKey.getPrivateKey(context: context) else { return }
            defer { masterKeyData.zeroOut() }
            guard
                let minted = try? Self.deriveUnclaimedIdentity(
                    masterKey: masterKeyData, claims: claims, deviceScope: deviceScope)
            else { return }
            await MainActor.run {
                let manager = AgentManager.shared
                guard var current = manager.agent(for: agentId), current.agentAddress == nil else { return }
                // Another mint may have landed on the same slot while this
                // one derived off-main; take a fresh one instead.
                let taken = manager.agents.contains { other in
                    other.id != agentId
                        && (other.agentAddress?.lowercased() == minted.address.lowercased()
                            || other.agentIndex == minted.path.index)
                }
                guard !taken else {
                    manager.assignAddressInBackground(to: current)
                    return
                }
                current.agentIndex = minted.path.index
                current.agentDeviceScope = minted.path.deviceScope
                current.agentAddress = minted.address
                manager.update(current)
            }
        }
    }

    public func assignAddress(to agent: Agent) throws {
        guard !agent.isBuiltIn, agent.agentAddress == nil else { return }
        guard MasterKey.exists() else { return }

        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 300
        context.interactionNotAllowed = true
        guard var masterKeyData = try? MasterKey.getPrivateKey(context: context) else { return }
        defer { masterKeyData.zeroOut() }

        let (path, address) = try Self.deriveUnclaimedIdentity(
            masterKey: masterKeyData, claims: identityClaims(), deviceScope: Self.currentDeviceScope())

        var updated = agent
        updated.agentIndex = path.index
        updated.agentDeviceScope = path.deviceScope
        updated.agentAddress = address
        update(updated)
    }

    /// Rotate an agent's cryptographic address: pick a fresh unused HMAC index,
    /// re-derive its address, persist, and revoke every active osk-v1 access
    /// key whose audience matched the previous address (those keys now grant
    /// access to a different identity, which is exactly the situation we're
    /// trying to undo).
    ///
    /// No-op for built-in agents. Throws if there's no master key in Keychain.
    /// Outcome of `rotateAddress(of:)`: what the agent was reachable as
    /// before, and what it is reachable as now. Callers propagate the change
    /// to every surface that pinned the old address (relay tunnel, workspace
    /// shares) — the rotation itself only touches the local record and keys.
    public struct AddressRotation: Equatable, Sendable {
        public let agentId: UUID
        public let previousAddress: String?
        public let newAddress: String
        public let newKeyPath: AgentKeyPath
    }

    @discardableResult
    public func rotateAddress(of agent: Agent) throws -> AddressRotation? {
        guard !agent.isBuiltIn else { return nil }
        guard MasterKey.exists() else { throw OsaurusIdentityError.keychainReadFailed }

        let context = OsaurusIdentityContext.biometric()
        var masterKeyData = try MasterKey.getPrivateKey(context: context)
        defer { masterKeyData.zeroOut() }

        let (path, newAddress) = try Self.deriveUnclaimedIdentity(
            masterKey: masterKeyData, claims: identityClaims(), deviceScope: Self.currentDeviceScope())
        let previousAddress = agent.agentAddress

        var updated = agent
        updated.agentIndex = path.index
        updated.agentDeviceScope = path.deviceScope
        updated.agentAddress = newAddress
        update(updated)

        if let previousAddress {
            revokeActiveKeys(forAudience: previousAddress)
        }
        return AddressRotation(
            agentId: agent.id,
            previousAddress: previousAddress,
            newAddress: newAddress,
            newKeyPath: path
        )
    }

    /// Clear an agent's cryptographic identity and revoke every active osk-v1
    /// access key whose audience pointed at it. The agent itself stays around
    /// (the user may want to keep its prompt / settings) but it loses signing
    /// authority until `assignAddress(to:)` is called again.
    public func revokeAddress(of agent: Agent) {
        guard !agent.isBuiltIn else { return }
        guard agent.agentAddress != nil || agent.agentIndex != nil else { return }

        let previousAddress = agent.agentAddress

        var updated = agent
        updated.agentIndex = nil
        updated.agentDeviceScope = nil
        updated.agentAddress = nil
        update(updated)

        if let previousAddress {
            revokeActiveKeys(forAudience: previousAddress)
        }
    }

    /// Write back a device scope that an older build dropped on re-save.
    /// Lossless: the stored address and index are untouched and every key
    /// minted for the agent stays valid — only the derivation path is
    /// restored so signing uses the right child key again. Callers pass the
    /// scope `IdentityHealthCheck` proved reproduces the stored address.
    ///
    /// Repairs across the whole list in one pass so a re-diagnose after the
    /// call sees no `recoverableScopeAgents`. Returns the number repaired.
    @discardableResult
    public func repairDeviceScope(for repairable: [Agent], scope: String) -> Int {
        guard !scope.isEmpty else { return 0 }
        var repaired = 0
        for agent in repairable {
            guard !agent.isBuiltIn, agent.agentAddress != nil, agent.agentIndex != nil,
                agent.agentDeviceScope == nil,
                let current = self.agent(for: agent.id)
            else { continue }
            var updated = current
            updated.agentDeviceScope = scope
            update(updated)
            repaired += 1
        }
        return repaired
    }

    /// Give every agent that shares its address with an older agent
    /// (`IdentityHealthCheck.duplicateAddressAgents`) a fresh one. Records
    /// minted while a build couldn't read every agent file reused the same
    /// slot, so two agents answered to one address.
    ///
    /// The record changes only once a new address is derived (non-interactive
    /// master-key read; a no-op without one). Keys for the old address are
    /// NOT revoked: that audience still belongs to the agent that keeps it.
    /// The re-addressed agent keeps its Remote Access setting, now served
    /// under its new address.
    func reassignDuplicateAddressesInBackground() {
        let duplicateIds = IdentityHealthCheck.duplicateAddressAgents(agents).map(\.id)
        guard !duplicateIds.isEmpty else { return }
        let claims = identityClaims()
        let deviceScope = Self.currentDeviceScope()
        Task.detached(priority: .utility) {
            guard MasterKey.exists() else { return }
            let context = LAContext()
            context.touchIDAuthenticationAllowableReuseDuration = 300
            context.interactionNotAllowed = true
            guard var masterKeyData = try? MasterKey.getPrivateKey(context: context) else { return }
            defer { masterKeyData.zeroOut() }
            var claimed = claims
            var minted: [(id: UUID, path: AgentKeyPath, address: OsaurusID)] = []
            for id in duplicateIds {
                guard
                    let identity = try? Self.deriveUnclaimedIdentity(
                        masterKey: masterKeyData, claims: claimed, deviceScope: deviceScope)
                else { return }
                claimed.indexes.insert(identity.path.index)
                claimed.addresses.insert(identity.address.lowercased())
                minted.append((id, identity.path, identity.address))
            }
            await MainActor.run { [minted] in
                AgentManager.shared.applyReassignedAddresses(minted)
            }
        }
    }

    func applyReassignedAddresses(_ minted: [(id: UUID, path: AgentKeyPath, address: OsaurusID)]) {
        for entry in minted {
            let stillDuplicate = IdentityHealthCheck.duplicateAddressAgents(agents).contains { $0.id == entry.id }
            guard stillDuplicate, var current = agent(for: entry.id), agent(byAddress: entry.address) == nil,
                !agents.contains(where: { $0.agentIndex == entry.path.index })
            else { continue }
            let previous = current.agentAddress ?? ""
            current.agentIndex = entry.path.index
            current.agentDeviceScope = entry.path.deviceScope
            current.agentAddress = entry.address
            update(current)
            // After the address change, so the old address resolves to the
            // agent that kept it.
            RelayTunnelManager.shared.handleAddressReassigned(agentId: entry.id, sharedAddress: previous)
            MobileConnectLog.write(
                "identity: \(entry.id.uuidString) shared \(previous.lowercased()) with an older agent; "
                    + "gave it \(entry.address.lowercased())"
            )
        }
    }

    /// Indices and addresses a freshly minted identity must not reuse: every
    /// loaded agent's, plus those of agent files this build can't decode
    /// (`AgentStore.reservedIdentities`).
    struct IdentityClaims: Sendable {
        var indexes: Set<UInt32>
        var addresses: Set<String>
    }

    func identityClaims() -> IdentityClaims {
        let reserved = AgentStore.reservedIdentities()
        return IdentityClaims(
            indexes: Set(agents.compactMap(\.agentIndex)).union(reserved.compactMap(\.index)),
            addresses: Set(agents.compactMap { $0.agentAddress?.lowercased() })
                .union(reserved.compactMap { $0.address?.lowercased() })
        )
    }

    private static func currentDeviceScope() -> String? {
        guard let scope = try? DeviceKey.currentDeviceId(), !scope.isEmpty else { return nil }
        return scope
    }

    /// The key path a freshly minted (or rotated) agent identity uses: the
    /// device-scoped v2 layout under this device's ID, at the first index
    /// not already claimed. Indices are never reused because
    /// previously-derived addresses may still be referenced by external
    /// clients holding osk-v1 tokens.
    ///
    /// Device scoping is what keeps two devices sharing one master from
    /// minting the same address for their respective agent #N. Falls back to
    /// the legacy master-global layout only when this device has no device
    /// ID yet (identity setup normally attests before any agent is minted).
    nonisolated static func firstUnclaimedPath(indexes: Set<UInt32>, deviceScope: String?) -> AgentKeyPath {
        var index: UInt32 = 0
        while indexes.contains(index) { index += 1 }
        if let deviceScope { return .deviceScoped(index: index, deviceScope: deviceScope) }
        return .legacy(index: index)
    }

    /// The first key path whose index and derived address no agent claims.
    /// An index can be free while its address is not: a record minted by a
    /// build that couldn't see every agent file may already hold it.
    nonisolated static func deriveUnclaimedIdentity(
        masterKey: Data,
        claims: IdentityClaims,
        deviceScope: String?
    ) throws -> (path: AgentKeyPath, address: OsaurusID) {
        var indexes = claims.indexes
        while true {
            let path = firstUnclaimedPath(indexes: indexes, deviceScope: deviceScope)
            let address = try AgentKey.deriveAddress(masterKey: masterKey, path: path)
            if !claims.addresses.contains(address.lowercased()) { return (path, address) }
            indexes.insert(path.index)
        }
    }

    /// Revoke every still-active osk-v1 access key whose audience matches
    /// `audience`. Used by both rotate and revoke paths so the revocation
    /// behavior stays in lock-step.
    private func revokeActiveKeys(forAudience audience: OsaurusID) {
        for key in APIKeyManager.shared.listKeys(forAudience: audience) where !key.revoked {
            APIKeyManager.shared.revoke(id: key.id)
        }
    }

    /// Delete an agent by ID
    @discardableResult
    public func delete(id: UUID) async -> AgentDeleteResult {
        guard AgentStore.delete(id: id) else {
            return AgentDeleteResult(deleted: false, sandboxCleanupNotice: nil)
        }

        // If we deleted the active agent, switch to default
        if activeAgentId == id {
            setActiveAgent(Agent.defaultId)
        }
        // …and new chats fall back to the Orchestrator.
        if newChatAgentId == id {
            setNewChatAgent(Agent.defaultId)
        }

        // Drop the agent from the DEFAULT / main-chat spawn pool. Agent
        // UUIDs are never reused, so a stale entry would keep the
        // orchestrator's delegation surface visible (pool "non-empty")
        // while advertising a target that can no longer resolve.
        _ = SubagentConfigurationStore.mutate { config in
            config.spawnableAgentIDs.removeAll { $0 == id }
        }
        SetupStateStore.shared.clear(id)
        // …and from every remaining custom agent's own allow-list, so no
        // launcher anywhere keeps advertising a target that no longer exists.
        pruneSpawnableAgentID(id)

        refresh()

        // Tear down plugin state FIRST and wait for it to finish. Plugins
        // deregister webhooks inside `on_config_changed(tunnel_url="")`
        // and read their per-agent keys and config while doing so, so both
        // must still exist at that point.
        await PluginManager.shared.tearDownPluginsForRemovedAgent(agentId: id)

        // The agent's plugin config (`tunnel_url`, undeclared `config_set`
        // values, and plugin secrets saved before Keys) would otherwise
        // stay in the Keychain with no owner.
        await Task.detached(priority: .utility) { ToolSecretsKeychain.deleteAllSecrets(forAgent: id) }.value
        // The agent's own keys. Keys shared with all agents are untouched.
        await CredentialStore.current.perform { $0.deleteAll(agentId: id) }
        // Its sign-in session picks; the sessions stay for other agents.
        SignInSessionStore.shared.removeAgent(id)

        // Remove the agent's proactive channel destinations. Agent UUIDs
        // are never reused, so leaving the bindings behind would only
        // create permanent orphans in `agent-channels.json`.
        try? AgentChannelConnectionManager.shared.deleteBindings(agentId: id)

        // Delete the agent's chat sessions and accumulated memory. Agent
        // UUIDs are never reused, so without this the sessions, pinned
        // facts, episodes, and raw transcripts of a deleted agent sat in
        // the databases forever with no UI left that could reach them.
        await ChatSessionsManager.shared.deleteAll(for: id)
        let agentScope = id.uuidString
        await Task.detached(priority: .userInitiated) {
            let db = MemoryDatabase.shared
            if !db.isOpen { try? db.open() }
            try? db.deletePinnedFacts(forAgent: agentScope)
            try? db.deleteEpisodes(forAgent: agentScope)
            try? db.deleteConversationMemory(forAgent: agentScope)
        }.value

        // Drop the agent's vector index: the in-memory VecturaKit instance
        // (so a long-lived process doesn't accumulate one per deleted
        // agent) and the on-disk store, which is now all deleted content.
        await MemorySearchService.shared.deleteAgentIndex(agentId: agentScope)

        // Wipe the agent's native browser profile (cookies / sign-ins /
        // history) and drop its session-catalog record. Without this a
        // deleted agent's authenticated WebKit store would sit on disk
        // forever with nothing left that can open — or reset — it.
        await BrowserSessionManager.shared.resetSession(for: id)

        // Notify remaining subscribers. Plugin webhook deregistration
        // already happened synchronously above; PluginManager's own
        // `.agentRemoved` handler only performs an idempotent repeat
        // (deduped plugin-side).
        NotificationCenter.default.post(
            name: .agentRemoved,
            object: nil,
            userInfo: ["agentId": id]
        )

        let cleanupNotice = await SandboxAgentProvisioner.shared.unprovision(agentId: id).notice
        return AgentDeleteResult(deleted: true, sandboxCleanupNotice: cleanupNotice)
    }

    /// Remove `id` from every stored custom agent's `spawnableAgentIDs` and
    /// persist the ones that changed. Runs on delete; `pruneStaleSpawnableAgentIDs`
    /// runs the same sweep across all ids on load.
    private func pruneSpawnableAgentID(_ id: UUID) {
        for var agent in AgentStore.loadAll() where !agent.isBuiltIn {
            guard agent.settings.spawnableAgentIDs.contains(id) else { continue }
            agent.settings.spawnableAgentIDs.removeAll { $0 == id }
            agent.updatedAt = Date()
            AgentStore.save(agent)
        }
    }

    /// Drop every `spawnableAgentIDs` entry (Orchestrator pool and each custom
    /// agent's allow-list) that no longer names a live agent. Agent UUIDs are
    /// never reused, so an id with no agent behind it can only be a leftover
    /// from a deletion that raced an open editor or an older build.
    func pruneStaleSpawnableAgentIDs() {
        let stored = AgentStore.loadAll()
        let live = Set(stored.map(\.id)).union([Agent.defaultId])
        for var agent in stored where !agent.isBuiltIn {
            let pruned = agent.settings.spawnableAgentIDs.filter { live.contains($0) }
            guard pruned.count != agent.settings.spawnableAgentIDs.count else { continue }
            agent.settings.spawnableAgentIDs = pruned
            AgentStore.save(agent)
        }
        _ = SubagentConfigurationStore.mutate { config in
            config.spawnableAgentIDs.removeAll { !live.contains($0) }
        }
    }

    /// The model a new agent inherits when none is given: the Orchestrator's
    /// current model (falling back to the chat default). Same-model workers
    /// never trigger a local model swap out of the box.
    public func orchestratorModelForNewAgents() -> String? {
        let model = DefaultAgentConfigurationStore.load().defaultModel
            ?? ChatConfigurationStore.load().defaultModel
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Get an agent by ID
    public func agent(for id: UUID) -> Agent? {
        guard let offset = agentIndex[id], agents.indices.contains(offset) else {
            return nil
        }
        return agents[offset]
    }

    /// Get an agent by its crypto address (case-insensitive)
    public func agent(byAddress address: String) -> Agent? {
        let lower = address.lowercased()
        return agents.first { $0.agentAddress?.lowercased() == lower }
    }

    /// Resolve a string identifier to an agent UUID.
    /// Tries UUID parsing first, then falls back to crypto address lookup.
    public func resolveAgentId(_ identifier: String) -> UUID? {
        if let uuid = UUID(uuidString: identifier) {
            return agents.contains(where: { $0.id == uuid }) ? uuid : nil
        }
        return agent(byAddress: identifier)?.id
    }

    // MARK: - Active Agent Persistence

    private static let activeAgentKey = "activeAgentId"

    private func loadActiveAgentId() -> UUID? {
        guard let string = UserDefaults.standard.string(forKey: Self.activeAgentKey) else { return nil }
        return UUID(uuidString: string)
    }

    private func saveActiveAgentId(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: Self.activeAgentKey)
    }

    private static let newChatAgentKey = "newChatAgentId"

    private func loadNewChatAgentId() -> UUID? {
        guard let string = UserDefaults.standard.string(forKey: Self.newChatAgentKey) else { return nil }
        return UUID(uuidString: string)
    }

    private func saveNewChatAgentId(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: Self.newChatAgentKey)
    }
}

// MARK: - Agent Configuration Helpers

extension AgentManager {
    /// Whether the sandbox (autonomous exec) toggle should default ON for
    /// newly created custom agents.
    ///
    /// Gated on sandbox availability: macOS 26+ uses the Linux VM and older
    /// supported hosts use the Seatbelt fallback. If neither backend exists,
    /// defaulting on would only inject an unusable placeholder into the
    /// model's schema. Reading the synchronously seeded published availability
    /// keeps this stable from the first frame and lets tests force a value via
    /// `SandboxManager.State.shared.availability`.
    @MainActor
    public static var sandboxEnabledByDefault: Bool {
        SandboxManager.State.shared.availability.isAvailable
    }

    /// The `autonomousExec` to seed onto a newly created custom agent when it
    /// has made no explicit choice and the sandbox defaults ON: enabled where
    /// supported, else `nil` (off). Never applied on edit/import/duplicate,
    /// which must preserve the source agent's value. (The built-in Default
    /// agent is configuration-only and never uses the sandbox — see
    /// `effectiveAutonomousExec`.)
    @MainActor
    public static var sandboxDefaultAutonomousExec: AutonomousExecConfig? {
        sandboxEnabledByDefault ? AutonomousExecConfig(enabled: true) : nil
    }

    /// Get the effective sandbox execution config for an agent.
    ///
    /// The built-in Default ("Osaurus") agent is configuration-only: it never
    /// runs autonomous exec, so it always resolves to `nil` (off) regardless
    /// of any stored value or sandbox availability. Custom agents carry their
    /// own persisted value; an agent with no explicit choice defaults ON
    /// where the sandbox is supported — the chat chip is gone, so agent
    /// settings is the opt-out (which persists an explicit `enabled: false`).
    ///
    /// Reads availability from `SandboxManager.State.shared.availability` — the
    /// @MainActor-cached value seeded at launch — rather than calling
    /// `SandboxManager.resolveAvailability()` directly. The direct call crosses
    /// a Swift actor boundary synchronously, blocking the main thread whenever
    /// this is evaluated during SwiftUI body rendering (e.g. FloatingInputCard).
    @MainActor
    public func effectiveAutonomousExec(for agentId: UUID) -> AutonomousExecConfig? {
        let availability = SandboxManager.State.shared.availability
        if agentId == BuiltInWorker.code.agentId {
            return Self.codeWorkerAutonomousExec(availability: availability)
        }
        guard let agent = agent(for: agentId) else {
            return nil
        }
        return Self.resolvedAutonomousExec(for: agent, availability: availability)
    }

    /// Whether the agent's chats start in Code Mode (`Agent.codeModeOn`).
    /// The Code helper always does.
    @MainActor
    public func effectiveCodeMode(for agentId: UUID) -> Bool {
        if agentId == BuiltInWorker.code.agentId { return true }
        return agent(for: agentId)?.codeModeOn ?? false
    }

    /// The code worker has no `Agent.json` and no Sandbox settings to edit:
    /// it may write, run, and install, never create plugins or call the host
    /// back, and its network is whatever the container's other members allow.
    static func codeWorkerAutonomousExec(availability: SandboxAvailability) -> AutonomousExecConfig? {
        guard availability.isAvailable else { return nil }
        return AutonomousExecConfig(
            enabled: true, pluginCreate: false, sandboxNetworkEnabled: true, sandboxAllowedDomains: nil,
            backgroundProcessEnabled: false, hostServicesEnabled: false)
    }

    /// Pure policy seam used by effective resolution and rollout tests.
    static func resolvedAutonomousExec(
        for agent: Agent,
        availability: SandboxAvailability
    ) -> AutonomousExecConfig? {
        // Single resolution point, so hard-off here also stops
        // `SandboxToolRegistrar` from provisioning a VM for the Default agent.
        if agent.id == Agent.defaultId || agent.id == Agent.architectId {
            return nil
        }
        if agent.id == BuiltInWorker.code.agentId {
            return codeWorkerAutonomousExec(availability: availability)
        }

        if let config = agent.autonomousExec {
            return config
        }

        // Unconfigured agent: sandbox on by default on supported machines.
        guard availability.isAvailable else { return nil }
        return AutonomousExecConfig(enabled: true)
    }

    // MARK: - Host folder vs sandbox

    /// The sandbox config an agent should be left with once a trusted host
    /// folder is attached to one of its chats. A host folder and the VM are
    /// mutually exclusive: `resolveExecutionMode` lets the sandbox win, so
    /// while it is on the folder is silently suspended and the model only
    /// sees `/workspace/agents/<id>/`. With the sandbox on by default for
    /// every custom agent and no in-chat toggle, the folder selection is the
    /// user's explicit choice and must turn the sandbox off. Takes the
    /// *effective* config so an unconfigured (implicitly ON) agent gets an
    /// explicit opt-out persisted. Returns nil when nothing needs to change.
    static func autonomousExecForHostFolder(
        effective: AutonomousExecConfig?
    ) -> AutonomousExecConfig? {
        guard var config = effective, config.enabled else { return nil }
        config.enabled = false
        return config
    }

    /// Disable the agent's sandbox because a trusted host folder was
    /// selected for its chat (composer folder chip, or a project's working
    /// folder applied to a new chat). Returns true when a change was
    /// persisted, false when the sandbox was already off.
    @discardableResult
    public func disableSandboxForHostFolder(agentId: UUID) async throws -> Bool {
        guard
            let config = Self.autonomousExecForHostFolder(
                effective: effectiveAutonomousExec(for: agentId)
            )
        else { return false }
        try await updateAutonomousExec(config, for: agentId)
        return true
    }

    // MARK: - Working folder (sticky per agent)

    /// The agent's persisted working folder, or nil when the agent has none
    /// or is unknown. The built-in Orchestrator (`Agent.defaultId`) stores
    /// its folder in `DefaultAgentConfiguration` (read-only for itself,
    /// inherited read/write by folder-less subagents). Either component may
    /// be nil on its own: a stale bookmark leaves the path as a plain-path
    /// fallback.
    public func workingFolder(for agentId: UUID) -> (bookmark: Data?, path: String?)? {
        if agentId == Agent.defaultId {
            let config = DefaultAgentConfigurationStore.load()
            guard config.hasWorkingFolder else { return nil }
            return (config.workingFolderBookmark, config.workingFolderPath)
        }
        guard let agent = agent(for: agentId) else { return nil }
        return workingFolder(for: agent)
    }

    /// Agent-instance overload that avoids a second `agents` array access.
    /// Pass a pre-fetched `Agent` value to skip the `agent(for:)` lookup (and
    /// the associated `@Published` property read) when iterating over a
    /// snapshot of the agents array.
    func workingFolder(for agent: Agent) -> (bookmark: Data?, path: String?)? {
        if agent.id == Agent.defaultId {
            let config = DefaultAgentConfigurationStore.load()
            guard config.hasWorkingFolder else { return nil }
            return (config.workingFolderBookmark, config.workingFolderPath)
        }
        let hasFolder =
            agent.workingFolderBookmark != nil || agent.workingFolderPath?.isEmpty == false
        guard hasFolder else { return nil }
        return (agent.workingFolderBookmark, agent.workingFolderPath)
    }

    /// Remember `bookmark`/`path` as the agent's working folder so every
    /// fresh chat and every folder-less dispatch for this agent inherits it.
    /// Called by the composer folder chip (the chip is the source of truth:
    /// the last user pick wins) and by the agent editor. The Orchestrator's
    /// folder lands in `DefaultAgentConfiguration`. No-op for unknown ids.
    /// Pass both nil to forget the folder (see `clearWorkingFolder`).
    public func updateWorkingFolder(for agentId: UUID, bookmark: Data?, path: String?) {
        let normalizedPath = path?.isEmpty == false ? path : nil
        if agentId == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            guard config.workingFolderBookmark != bookmark || config.workingFolderPath != normalizedPath
            else { return }
            config.workingFolderBookmark = bookmark
            config.workingFolderPath = normalizedPath
            DefaultAgentConfigurationStore.save(config)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
            return
        }
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        guard agent.workingFolderBookmark != bookmark || agent.workingFolderPath != normalizedPath
        else { return }
        agent.workingFolderBookmark = bookmark
        agent.workingFolderPath = normalizedPath
        agent.updatedAt = Date()
        AgentStore.save(agent)
        // Update in place (same reasoning as `updateDefaultModel`): the saved
        // agent is the only record that changed, and a full reload on the
        // main thread is what the folder chip click would otherwise pay for.
        if let index = agents.firstIndex(where: { $0.id == agent.id }) {
            var updatedAgents = agents
            updatedAgents[index] = agent
            installAgentSnapshot(updatedAgents)
        } else {
            refresh()
        }
        NotificationCenter.default.post(name: .agentUpdated, object: agentId)
    }

    /// Forget the agent's working folder. The composer chip's Clear action
    /// lands here so a cleared chip also stops seeding new chats/dispatches.
    public func clearWorkingFolder(for agentId: UUID) {
        updateWorkingFolder(for: agentId, bookmark: nil, path: nil)
    }

    /// Claude Code backend config for an agent, falling back to the safe
    /// default (agent mode, read-only tools) when the agent predates the
    /// setting or doesn't exist.
    public func effectiveClaudeCodeConfig(for agentId: UUID) -> ClaudeCodeAgentConfig {
        if agentId == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().claudeCode ?? .default
        }
        if agentId == Agent.architectId { return ArchitectConfigurationStore.load().claudeCode ?? .default }
        return agent(for: agentId)?.claudeCode ?? .default
    }

    /// Persist the Claude Code backend config for an agent.
    ///
    /// Mirrors `updateAutonomousExec`'s split between the Default agent (whose
    /// settings live in `DefaultAgentConfigurationStore`) and stored agents.
    public func updateClaudeCodeConfig(_ config: ClaudeCodeAgentConfig, for agentId: UUID) {
        if agentId == Agent.defaultId {
            var defaultConfig = DefaultAgentConfigurationStore.load()
            defaultConfig.claudeCode = config
            DefaultAgentConfigurationStore.save(defaultConfig)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
        } else if agentId == Agent.architectId {
            ArchitectConfigurationStore.update { $0.claudeCode = config }
        } else {
            guard var agent = agent(for: agentId) else { return }
            agent.claudeCode = config
            update(agent)
        }
    }

    /// Update sandbox execution config for an agent.
    ///
    /// Ordinary config edits use the notification-driven registration path.
    /// An explicit OFF→ON transition additionally awaits the registrar's
    /// coalesced first-use task, so UI success means real tools are ready.
    /// Provisioning itself still has one owner (`SandboxToolRegistrar`);
    /// this manager never races a direct `ensureProvisioned` call against it.
    /// `waitForSandbox: false` saves the switch and starts the sandbox without
    /// waiting for it, as the paired phone needs: a cold boot can download for
    /// minutes, longer than its request lives. A failure is then only logged,
    /// as it is for the Mac's own launch-time boot.
    public func updateAutonomousExec(
        _ config: AutonomousExecConfig?,
        for agentId: UUID,
        waitForSandbox: Bool = true
    ) async throws {
        let wasEnabled = effectiveAutonomousExec(for: agentId)?.enabled ?? false
        let willBeEnabled = config?.enabled ?? false

        // Save config first so the UI reflects the new state immediately
        // (enables loading indicator while provisioning runs).
        if agentId == Agent.defaultId {
            var defaultConfig = DefaultAgentConfigurationStore.load()
            defaultConfig.autonomousExec = config
            DefaultAgentConfigurationStore.save(defaultConfig)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
        } else {
            guard var agent = agent(for: agentId) else { return }
            agent.autonomousExec = config
            update(agent)
        }

        if willBeEnabled && !wasEnabled {
            // Toggling the sandbox on is an explicit user opt-in: clear any
            // prior failure cool-down and boot the container now (cold-
            // provisioning if needed), bypassing the `setupComplete` gate that
            // keeps the default-ON chip from auto-downloading at launch.
            // `provisionOnDemand` resets the startup-failure tracking for us.
            if waitForSandbox {
                try await SandboxToolRegistrar.shared.provisionOnDemand(for: agentId)
            } else {
                Task { @MainActor in
                    do {
                        try await SandboxToolRegistrar.shared.provisionOnDemand(for: agentId)
                    } catch {
                        print("[Osaurus] Sandbox failed to start for agent \(agentId): \(error)")
                    }
                }
            }
        }

    }

    /// Get the effective system prompt for an agent (combining with global if needed)
    public func effectiveSystemPrompt(for agentId: UUID) -> String {
        if agentId == Agent.configuratorId {
            return ConfiguratorConfigurationStore.load().systemPrompt
        }
        guard let agent = agent(for: agentId) else {
            return DefaultAgentConfigurationStore.load().systemPrompt
        }

        // Default agent reads from its own dedicated configuration store
        // (`default-agent.json`); these fields used to live on
        // `ChatConfiguration` but were split out so the Settings UI
        // can honestly separate "Global Chat" from "Default Agent".
        if agent.id == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().systemPrompt
        }

        // The Architect's extra instructions, appended after its fixed
        // persona by `SystemPromptComposer`.
        if agent.id == Agent.architectId {
            return ArchitectConfigurationStore.load().systemPrompt
        }

        // Custom agents use their own system prompt
        return agent.systemPrompt
    }

    /// Get the effective model for an agent
    /// For custom agents without a model set, falls back to global "new agent" default
    public func effectiveModel(for agentId: UUID) -> String? {
        let defaultAgentModel = DefaultAgentConfigurationStore.load().defaultModel
        if agentId == Agent.configuratorId {
            return ConfiguratorConfigurationStore.load().resolvedModel
                ?? defaultAgentModel
                ?? ChatConfigurationStore.load().defaultModel
        }
        guard let agent = agent(for: agentId) else {
            return defaultAgentModel ?? ChatConfigurationStore.load().defaultModel
        }
        return effectiveModel(for: agent, defaultAgentModel: defaultAgentModel)
    }

    /// Agent-instance overload that avoids a second `agents` array access.
    /// Pass a pre-fetched `Agent` value to skip the `agent(for:)` lookup (and
    /// the associated `@Published` property read) when iterating over a
    /// snapshot of the agents array.
    func effectiveModel(for agent: Agent, defaultAgentModel: String? = nil) -> String? {
        let defaultAgentModel = defaultAgentModel ?? DefaultAgentConfigurationStore.load().defaultModel

        if agent.id == Agent.defaultId {
            return defaultAgentModel
        }

        if agent.id == Agent.architectId {
            return ArchitectConfigurationStore.load().model
                ?? defaultAgentModel
                ?? ChatConfigurationStore.load().defaultModel
        }

        // Custom agent: prefer agent's own model, then the last one picked
        // in its chats. With neither, fall back to the global "default model
        // for new agents" (still on `ChatConfiguration` since it's the seed
        // value for newly created custom agents), and then to the Default
        // agent's own model.
        return agent.defaultModel
            ?? agent.lastUsedModel
            ?? ChatConfigurationStore.load().defaultModel
            ?? defaultAgentModel
    }

    /// The model every chat with this agent must run on, or nil when each
    /// chat chooses its own. A model set in a custom agent's configuration
    /// is always a lock, until the configuration changes. The built-in
    /// agents are never locked, and an agent on a harness has no model here.
    public func lockedModel(for agentId: UUID?) -> String? {
        guard let agentId, let agent = agent(for: agentId) else { return nil }
        return Self.lockedModel(of: agent)
    }

    nonisolated static func lockedModel(of agent: Agent) -> String? {
        guard !agent.isBuiltIn, (agent.runtime ?? .builtIn) == .builtIn,
            let model = agent.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty
        else { return nil }
        return model
    }

    /// Get the effective temperature for an agent
    public func effectiveTemperature(for agentId: UUID) -> Float? {
        if agentId == Agent.configuratorId {
            return ConfiguratorConfigurationStore.load().temperature
        }
        guard let agent = agent(for: agentId) else {
            return DefaultAgentConfigurationStore.load().temperature
        }

        if agent.id == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().temperature
        }

        return agent.temperature
    }

    /// Get the effective max tokens for an agent
    public func effectiveMaxTokens(for agentId: UUID) -> Int? {
        guard let agent = agent(for: agentId) else {
            return DefaultAgentConfigurationStore.load().maxTokens
        }

        if agent.id == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().maxTokens
        }

        return agent.maxTokens
    }

    /// Custom-agent overrides only; the built-in agent keeps its existing configuration contract.
    public func effectiveGenerationSettings(for agentId: UUID) -> AgentGenerationSettings? {
        guard let agent = agent(for: agentId), agent.id != Agent.defaultId else { return nil }
        return agent.generationSettings
    }

    /// Explicitly update a saved agent override, never the shared Server mode.
    /// Nil removes only this override; unrelated saved generation fields remain intact.
    public func updateSpeculativeDecoding(_ enabled: Bool?, for agentId: UUID) {
        updateGenerationSettings(for: agentId) { $0.speculativeDecoding = enabled }
    }

    /// Explicit update of saved agent reasoning; chat choices use conversation controls.
    /// Switching control kind replaces only reasoning fields, including their JSON aliases.
    public func updateReasoning(enableThinking: Bool?, effort: String?, for agentId: UUID) {
        updateGenerationSettings(for: agentId) { settings in
            settings.enableThinking = enableThinking
            settings.reasoningEffort = effort
            if var kwargs = settings.templateKwargs {
                for key in ["enable_thinking", "thinking", "reasoning_effort", "reasoning_strength"] {
                    kwargs.removeValue(forKey: key)
                }
                settings.templateKwargs = kwargs.isEmpty ? nil : kwargs
            }
        }
    }

    /// Carry this agent's saved Thinking/effort over to the model it now uses.
    /// Off is translated into the new model's vocabulary; anything else the
    /// model does not offer goes back to Inherit, with a toast naming it.
    func reconcileReasoningWithModel(for agentId: UUID) {
        guard let agent = agent(for: agentId), !agent.isBuiltIn,
            let settings = agent.generationSettings,
            settings.enableThinking != nil || settings.reasoningEffort != nil,
            let model = effectiveModel(for: agent)
        else { return }
        Task { @MainActor [weak self] in
            let choices = await AgentGenerationReasoningChoices.resolve(modelID: model, isLocal: false)
            self?.applyReasoningTranslation(using: choices, model: model, agentIds: [agentId])
        }
    }

    /// Apply a translation computed for `model` to every listed custom agent that
    /// still runs on it, so a repair found at send time also fixes the saved agent.
    @discardableResult
    func applyReasoningTranslation(
        using choices: AgentGenerationReasoningChoices,
        model: String,
        agentIds: [UUID]? = nil
    ) -> [UUID] {
        let defaultAgentModel = DefaultAgentConfigurationStore.load().defaultModel
        let candidates = agents.filter { agent in
            !agent.isBuiltIn && (agentIds?.contains(agent.id) ?? true)
                && effectiveModel(for: agent, defaultAgentModel: defaultAgentModel) == model
        }
        var changed: [UUID] = []
        for agent in candidates {
            guard let settings = agent.generationSettings else { continue }
            let translation = choices.translate(settings)
            guard translation.isChanged else { continue }
            updateGenerationSettings(for: agent.id) {
                $0.enableThinking = translation.settings.enableThinking
                $0.reasoningEffort = translation.settings.reasoningEffort
            }
            changed.append(agent.id)
            if let notice = translation.clearedNotice(
                agentName: agent.name, modelName: Self.modelDisplayName(model))
            {
                ToastManager.shared.warning(notice.title, message: notice.message)
            }
        }
        return changed
    }

    /// Send-time repair for agents whose saved reasoning came from another model.
    /// Saves the translation only when every value carries over; returns the
    /// names of the agents on `model` that hold these stale values.
    func repairStaleReasoning(
        model: String,
        choices: AgentGenerationReasoningChoices,
        settings: AgentGenerationSettings
    ) -> [String] {
        let defaultAgentModel = DefaultAgentConfigurationStore.load().defaultModel
        let affected = agents.filter { agent in
            guard !agent.isBuiltIn, let saved = agent.generationSettings,
                effectiveModel(for: agent, defaultAgentModel: defaultAgentModel) == model
            else { return false }
            return (settings.enableThinking == nil || saved.enableThinking == settings.enableThinking)
                && (settings.reasoningEffort == nil || saved.reasoningEffort == settings.reasoningEffort)
                && choices.reasoningIssue(settings: saved) != nil
        }
        if choices.translate(settings).clearedLabels.isEmpty {
            applyReasoningTranslation(using: choices, model: model, agentIds: affected.map(\.id))
        }
        return affected.map(\.name)
    }

    private static func modelDisplayName(_ model: String) -> String {
        ModelPickerItemCache.shared.items.first { $0.id == model }?.displayName ?? model
    }

    private func updateGenerationSettings(
        for agentId: UUID, _ update: (inout AgentGenerationSettings) -> Void
    ) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        var settings = agent.generationSettings ?? AgentGenerationSettings()
        update(&settings)
        guard settings != (agent.generationSettings ?? AgentGenerationSettings()) else { return }
        agent.generationSettings = settings.isEmpty ? nil : settings
        agent.updatedAt = Date()
        AgentStore.save(agent)
        // A picker action changes one record; avoid re-reading every agent on the UI thread.
        if let index = agentIndex[agentId], agents.indices.contains(index) {
            var updatedAgents = agents
            updatedAgents[index] = agent
            installAgentSnapshot(updatedAgents)
        }
        NotificationCenter.default.post(name: .agentUpdated, object: agentId)
    }

    /// Resolve every per-agent capability flag in one place, applying the
    /// default-agent overrides and global memory switch centrally. This is
    /// the single source of truth; the narrower `effective*` accessors and
    /// `AgentConfigSnapshot.capture` all read from here.
    ///
    /// Default agent: tools are always available, memory comes from the global
    /// switch, and the editable per-agent capabilities
    /// (DB, charts, speak, recall, self-scheduling) are hard-off — the
    /// default agent is locked to its fixed baseline.
    public func effectiveCapabilities(for agentId: UUID) -> AgentCapabilities {
        let globalMemoryEnabled = MemoryConfigurationStore.load().enabled

        // The Configurator's New Agent chat: tools on (its surface is fixed
        // in the composer), no memory recorded or injected.
        if agentId == Agent.configuratorId {
            return AgentCapabilities(
                toolsEnabled: true, memoryEnabled: false, dbEnabled: false, renderChartEnabled: false,
                speakEnabled: false, searchMemoryEnabled: false, webSearchEnabled: false,
                selfSchedulingEnabled: false, enabledAppleApps: [])
        }

        // Unknown agent or the default agent: baseline capabilities (tools
        // always available, memory from the global switch,
        // editable per-agent capabilities hard-off).
        guard let agent = agent(for: agentId), agent.id != Agent.defaultId else {
            return AgentCapabilities(
                toolsEnabled: true,
                memoryEnabled: globalMemoryEnabled,
                dbEnabled: false,
                renderChartEnabled: false,
                speakEnabled: false,
                searchMemoryEnabled: false,
                // Native web search stays on for the default agent — free
                // providers work with zero config and this replaces the
                // osaurus.search plugin's always-available tools.
                webSearchEnabled: true,
                selfSchedulingEnabled: false,
                computerUseEnabled: false,
                screenContextEnabled: false,
                // Like Computer Use, Browser Use is a custom-agent capability:
                // the Default agent is locked to its fixed baseline and never
                // gets browser access.
                browserUseEnabled: false,
                // Apple app tools are custom-agent capabilities too: the
                // Default agent provisions them on other agents through
                // `osaurus_config` and never calls them itself.
                enabledAppleApps: []
            )
        }

        return AgentCapabilities(
            toolsEnabled: agent.toolsEnabled,
            // Per-agent memory AND the global switch must both be on.
            memoryEnabled: agent.memoryEnabled && globalMemoryEnabled,
            dbEnabled: agent.settings.dbEnabled,
            renderChartEnabled: agent.settings.renderChartEnabled,
            speakEnabled: agent.settings.speakEnabled,
            searchMemoryEnabled: agent.settings.searchMemoryEnabled,
            webSearchEnabled: agent.settings.webSearchEnabled,
            selfSchedulingEnabled: agent.settings.selfSchedulingEnabled,
            computerUseEnabled: agent.settings.computerUseEnabled,
            // Screen context is a child of Computer Use: both the per-agent
            // screen-context flag AND Computer Use itself must be on.
            screenContextEnabled: agent.settings.computerUseEnabled
                && agent.settings.screenContextEnabled,
            browserUseEnabled: agent.settings.browserUseEnabled,
            spawnDelegationEnabled: agent.settings.spawnDelegationEnabled,
            imageEnabled: agent.settings.imageEnabled,
            videoEnabled: agent.settings.videoEnabled,
            spawnableAgentIDs: agent.settings.spawnableAgentIDs,
            spawnableAgentNames: agent.settings.legacySpawnableAgentNames,
            spawnableWorkspaceAgents: agent.settings.spawnableWorkspaceAgents,
            knowledgeEnabled: agent.settings.knowledgeEnabled,
            knowledgeCollectionIds: agent.settings.knowledgeCollectionIds,
            // Curator is a child of the knowledge opt-in.
            knowledgeCuratorEnabled: agent.settings.knowledgeEnabled
                && agent.settings.knowledgeCuratorEnabled,
            enabledAppleApps: agent.settings.enabledAppleApps,
            calculatorEnabled: agent.settings.calculatorEnabled,
            redactionToolsEnabled: agent.settings.redactionToolsEnabled,
            taskChecklistEnabled: agent.settings.taskChecklistEnabled,
            clarifyEnabled: agent.settings.clarifyEnabled,
            artifactsEnabled: agent.settings.artifactsEnabled,
            skillsEnabled: agent.settings.skillsEnabled
        )
    }

    /// Knowledge collections the agent may search/read: its grant list,
    /// filtered to enabled collections, empty when the opt-in is off.
    /// This is the execution-time scope source for the knowledge tools —
    /// the tools resolve it via `ChatExecutionContext.currentAgentId`, so
    /// the grant list (not the model-visible schema) is the boundary.
    public func effectiveKnowledgeCollections(for agentId: UUID) -> [KnowledgeCollection] {
        let caps = effectiveCapabilities(for: agentId)
        guard caps.knowledgeEnabled, !caps.knowledgeCollectionIds.isEmpty else { return [] }
        return KnowledgeManager.shared.enabledCollections(withIds: caps.knowledgeCollectionIds)
    }

    /// Whether tools are disabled for an agent. Thin negative-polarity
    /// wrapper over `effectiveCapabilities` for callers that still speak
    /// the disable vocabulary.
    public func effectiveToolsDisabled(for agentId: UUID) -> Bool {
        !effectiveCapabilities(for: agentId).toolsEnabled
    }

    /// Whether the Agent DB feature is enabled for an agent (spec §5.5).
    /// Hard-off for the default agent (DB is per-agent user data).
    public func effectiveDBEnabled(for agentId: UUID) -> Bool {
        effectiveCapabilities(for: agentId).dbEnabled
    }

    /// Whether memory is disabled for an agent. Negative-polarity wrapper
    /// over `effectiveCapabilities` (folds in the global memory switch).
    public func effectiveMemoryDisabled(for agentId: UUID) -> Bool {
        !effectiveCapabilities(for: agentId).memoryEnabled
    }

    /// Get the effective tool selection mode for an agent.
    /// Default agent reads from `DefaultAgentConfiguration.toolSelectionMode` (defaulting to .auto).
    public func effectiveToolSelectionMode(for agentId: UUID) -> ToolSelectionMode {
        guard let agent = agent(for: agentId) else { return .auto }
        if agent.id == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().toolSelectionMode ?? .auto
        }
        return agent.toolSelectionMode ?? .auto
    }

    /// Get the manually selected tool names for an agent, or nil when not in manual mode.
    public func effectiveManualToolNames(for agentId: UUID) -> [String]? {
        guard let agent = agent(for: agentId) else { return nil }
        if agent.id == Agent.defaultId {
            let config = DefaultAgentConfigurationStore.load()
            guard config.toolSelectionMode == .manual else { return nil }
            return config.manualToolNames
        }
        guard agent.toolSelectionMode == .manual else { return nil }
        return agent.manualToolNames
    }

    /// How the Orchestrator runs. Every other agent is `.router`, which no
    /// code path reads for them: only the Orchestrator has a mode.
    public func effectiveOrchestratorMode(for agentId: UUID) -> OrchestratorMode {
        guard agentId == Agent.defaultId else { return .router }
        return DefaultAgentConfigurationStore.load().orchestratorMode
    }

    /// Changes the Orchestrator's mode. Chats begun from here on belong to
    /// the new mode, and every list shows that mode's chats.
    public func setOrchestratorMode(_ mode: OrchestratorMode, at now: Date = Date()) {
        var configuration = DefaultAgentConfigurationStore.load()
        guard configuration.orchestratorMode != mode else { return }
        let previous = configuration.orchestratorMode
        var conversations = configuration.agentModeConversations ?? AgentModeConversations()
        conversations.modeChanged(to: mode, at: now)
        configuration.orchestratorMode = mode
        configuration.agentModeConversations = conversations
        DefaultAgentConfigurationStore.save(configuration)
        if mode == .agent { CapabilityIndexIdleRebuilder.shared.start() } else { CapabilityIndexIdleRebuilder.shared.stop() }
        ChatWindowManager.shared.orchestratorModeChanged(from: previous)
    }

    /// Tool names this agent has enabled (as a unified allow-list) regardless of mode.
    /// In Auto mode this scopes the pre-flight catalog; in Manual mode this is the strict
    /// allowlist. Returns `nil` for legacy / un-seeded agents — callers should treat that
    /// as "no scope, use the global registry" to preserve backwards compatibility.
    public func effectiveEnabledToolNames(for agentId: UUID) -> [String]? {
        guard let agent = agent(for: agentId) else { return nil }
        if agent.id == Agent.defaultId {
            return DefaultAgentConfigurationStore.load().manualToolNames
        }
        return agent.manualToolNames
    }

    /// Seed an agent's enabled tool set from the live registry the first time
    /// the user opens the new capability picker. Idempotent: only writes when the field
    /// is `nil`. Without seeding, `nil` would mean "no allowlist" at runtime — i.e. the
    /// agent gets the global registry, which is what legacy auto-mode agents already
    /// expect. After seeding, every per-item toggle is a real disable, even in Auto.
    public func seedEnabledCapabilitiesIfNeeded(
        for agentId: UUID,
        defaultToolNames: [String]
    ) {
        guard let agent = agent(for: agentId) else { return }
        if agent.id == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            if config.manualToolNames == nil {
                config.manualToolNames = defaultToolNames
                DefaultAgentConfigurationStore.save(config)
                NotificationCenter.default.post(name: .agentUpdated, object: Agent.defaultId)
            }
            return
        }
        if agent.manualToolNames == nil {
            var updated = agent
            updated.manualToolNames = defaultToolNames
            update(updated)
        }
    }

    /// Update the agent's enabled tool allowlist (used by the capability picker).
    /// Built-in Apple tool names are never stored here: their only switch is
    /// `settings.enabledAppleApps` (per app), so a stale allowlist entry can
    /// never disagree with the Abilities toggle.
    public func updateEnabledToolNames(_ names: [String], for agentId: UUID) {
        let names = Self.strippingAppleToolNames(names)
        if agentId == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            config.manualToolNames = names
            DefaultAgentConfigurationStore.save(config)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
            return
        }
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        agent.manualToolNames = names
        update(agent)
    }

    /// Replace the installed workflows a custom agent may call, each as its
    /// own `workflow_<slug>` tool. Built-ins are refused: the Orchestrator
    /// reaches workflows through `run_workflow`, the Architect never calls them.
    public func updateEnabledWorkflowIDs(_ ids: [UUID], for agentId: UUID) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        var seen = Set<UUID>()
        let unique = ids.filter { seen.insert($0).inserted }
        guard agent.settings.enabledWorkflowIDs != unique else { return }
        agent.settings.enabledWorkflowIDs = unique
        update(agent)
    }

    /// Disable a deleted workflow on every agent.
    public func removeWorkflowFromAllAgents(_ workflowID: UUID) {
        for agent in agents where agent.settings.enabledWorkflowIDs.contains(workflowID) {
            updateEnabledWorkflowIDs(agent.settings.enabledWorkflowIDs.filter { $0 != workflowID }, for: agent.id)
        }
    }

    /// Drop built-in Apple tool names from a manual allowlist.
    static func strippingAppleToolNames(_ names: [String]) -> [String] {
        names.filter { !AppleApp.allToolNames.contains($0) }
    }

    /// Replace the built-in Apple app families a custom agent may use. Written
    /// by the Tools picker's Apple groups (per app, never per tool). The
    /// Default agent never carries Apple tools, so it is refused here like
    /// every other built-in. Any Apple tool name that leaked into the manual
    /// allowlist (older builds, hand-edited config) is removed at the same
    /// time so the toggle stays the single source of truth.
    public func updateEnabledAppleApps(_ apps: Set<AppleApp>, for agentId: UUID) {
        guard agentId != Agent.defaultId,
            var agent = agent(for: agentId), !agent.isBuiltIn
        else { return }
        let cleaned = agent.manualToolNames.map(Self.strippingAppleToolNames)
        guard agent.settings.enabledAppleApps != apps || cleaned != agent.manualToolNames else { return }
        agent.settings.enabledAppleApps = apps
        agent.manualToolNames = cleaned
        update(agent)
    }

    /// Update the agent's tool selection mode (auto vs manual) without touching the
    /// enabled set. Used by the new picker's "Auto-discover" toggle.
    public func updateToolSelectionMode(_ mode: ToolSelectionMode, for agentId: UUID) {
        if agentId == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            config.toolSelectionMode = mode
            DefaultAgentConfigurationStore.save(config)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
            return
        }
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        agent.toolSelectionMode = mode
        update(agent)
    }

    /// Additively insert newly-discovered tool names into every agent that has already
    /// been seeded (`manualToolNames != nil`). Triggered by `.toolsListChanged`.
    /// Un-seeded agents are skipped — their semantic is "fall back to global registry"
    /// at the runtime layer, so they pick up new tools automatically without any write.
    /// The seeded tool list after auto-growing with newly registered tools —
    /// or nil when nothing should change. MANUAL mode is the user saying
    /// "only what I ticked": a plugin install, an MCP connect, or a
    /// declarative config apply must never append its tools to that list
    /// (it did, for every agent, since the picker seeding landed). Auto
    /// agents keep growing so a fresh plugin's tools are not silently
    /// disabled by the seeded picker.
    static func grownManualToolNames(
        current: [String]?,
        mode: ToolSelectionMode?,
        live liveNames: Set<String>
    ) -> [String]? {
        guard var current, mode != .manual else { return nil }
        let before = current.count
        for name in liveNames.sorted() where !current.contains(name) { current.append(name) }
        return current.count != before ? current : nil
    }

    public func growEnabledToolNames(_ liveNames: Set<String>) {
        var config = DefaultAgentConfigurationStore.load()
        if let grown = Self.grownManualToolNames(
            current: config.manualToolNames, mode: config.toolSelectionMode, live: liveNames)
        {
            config.manualToolNames = grown
            DefaultAgentConfigurationStore.save(config)
            NotificationCenter.default.post(name: .agentUpdated, object: Agent.defaultId)
        }

        var anyAgentChanged = false
        for agent in agents where !agent.isBuiltIn {
            guard
                let grown = Self.grownManualToolNames(
                    current: agent.manualToolNames, mode: agent.toolSelectionMode, live: liveNames)
            else { continue }
            var updated = agent
            updated.manualToolNames = grown
            updated.updatedAt = Date()
            AgentStore.save(updated)
            anyAgentChanged = true
        }
        if anyAgentChanged {
            refresh()
        }
    }

    // MARK: - Known capability registry snapshot

    /// Diff `live` against the persisted snapshot at `key`. Newly discovered
    /// names are passed to `grow`; the snapshot is then advanced per
    /// `diffKnownCapabilities`.
    private func growNewlyDiscoveredCapabilities(
        live: Set<String>,
        key: String,
        grow: (Set<String>) -> Void
    ) {
        let result = Self.diffKnownCapabilities(
            known: loadKnownNames(forKey: key),
            live: live
        )
        if !result.toGrow.isEmpty { grow(result.toGrow) }
        saveKnownNames(result.merged, forKey: key)
    }

    /// Pure transform behind `growNewlyDiscoveredCapabilities` — the
    /// regression seam for the "disabled capabilities come back on restart"
    /// bug. Returns which `live` names are newly discovered (and should be
    /// grown into seeded agents) plus the snapshot to persist.
    ///
    /// - A missing snapshot (`known == nil`, first observation) seeds without
    ///   growing, which protects already-disabled capabilities on the upgrade
    ///   path.
    /// - The merged snapshot is monotonic — we union, never replace. At startup
    ///   plugins register incrementally and each fires `.toolsListChanged` with
    ///   only a *partial* `live` set. Replacing the snapshot with a partial set
    ///   would drop the not-yet-loaded names, so when the rest of the plugins
    ///   finish loading their tools would look "newly discovered" and get
    ///   auto-grown back into agents the user had explicitly disabled them on.
    ///   Keeping every name we've ever seen means a disabled capability never
    ///   looks new again.
    static func diffKnownCapabilities(
        known: Set<String>?,
        live: Set<String>
    ) -> (toGrow: Set<String>, merged: Set<String>) {
        guard let known else {
            return (toGrow: [], merged: live)
        }
        return (toGrow: live.subtracting(known), merged: known.union(live))
    }

    /// Stored as a sorted `[String]` in `UserDefaults.standard` so the
    /// on-disk form is stable and diff-friendly. Returns `nil` when no
    /// snapshot has ever been written.
    private func loadKnownNames(forKey key: String) -> Set<String>? {
        guard let arr = UserDefaults.standard.array(forKey: key) as? [String] else { return nil }
        return Set(arr)
    }

    private func saveKnownNames(_ names: Set<String>, forKey key: String) {
        UserDefaults.standard.set(names.sorted(), forKey: key)
    }

    /// Set the model in an agent's configuration, which locks a custom
    /// agent's chats to it. A model picked in a chat goes through
    /// `updateLastUsedModel` instead.
    /// - Parameters:
    ///   - agentId: The agent to update
    ///   - model: The model ID to set (nil: each chat chooses, starting on
    ///     the global default)
    public func updateDefaultModel(for agentId: UUID, model: String?) {
        // The Default agent's model lives on its own configuration store.
        // The legacy `ChatConfiguration.defaultModel` is now repurposed as
        // the seed model for newly-created custom agents.
        if agentId == Agent.defaultId {
            var config = DefaultAgentConfigurationStore.load()
            config.defaultModel = model
            DefaultAgentConfigurationStore.save(config)
            NotificationCenter.default.post(name: .agentUpdated, object: agentId)
            return
        }

        if agentId == Agent.architectId {
            ArchitectConfigurationStore.update { $0.model = model }
            return
        }

        // Handle custom agents
        guard var agent = agent(for: agentId) else { return }
        guard !agent.isBuiltIn else {
            print("[Osaurus] Cannot update built-in agent's model")
            return
        }

        agent.defaultModel = model
        agent.lastUsedModel = nil
        saveModelChange(agent)
        // Open chats follow a lock that came or went (`applyModelLockChange`).
        NotificationCenter.default.post(name: .agentUpdated, object: agentId)
    }

    /// Remember a model picked outside the agent's configuration (a chat's
    /// picker, first-run setup), for new chats to open on. A built-in agent
    /// has no lock, so the pick is its model, as before. A custom agent with
    /// a model set is left alone.
    public func updateLastUsedModel(for agentId: UUID, model: String) {
        guard var agent = agent(for: agentId) else { return }
        guard !agent.isBuiltIn else {
            updateDefaultModel(for: agentId, model: model)
            return
        }
        guard agent.defaultModel == nil, agent.lastUsedModel != model else { return }
        agent.lastUsedModel = model
        saveModelChange(agent)
    }

    private func saveModelChange(_ changed: Agent) {
        var agent = AgentStore.markingSetModel(changed)
        agent.updatedAt = Date()
        AgentStore.save(agent)
        // Update in place instead of refresh(): a full AgentStore.loadAll
        // re-enumerates and re-decodes every agent file on the main thread,
        // which has hung on the model-picker click that lands here. The saved
        // agent is the only record that changed.
        if let index = agents.firstIndex(where: { $0.id == agent.id }) {
            var updatedAgents = agents
            updatedAgents[index] = agent
            installAgentSnapshot(updatedAgents)
        } else {
            refresh()
        }
        reconcileReasoningWithModel(for: agent.id)
    }

    /// Custom agents only: built-in agents always follow the global approval
    /// settings (`ToolApprovalResolver.scope`).
    public func updateToolApprovalMode(for agentId: UUID, mode: AgentToolApprovalMode) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn, agent.settings.toolApprovalMode != mode else { return }
        agent.settings.toolApprovalMode = mode
        update(agent)
    }

    /// Sets or, with nil, clears this agent's own policy for one tool.
    public func updateToolPolicy(for agentId: UUID, tool: String, policy: ToolPermissionPolicy?) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn, agent.settings.toolPolicies[tool] != policy else {
            return
        }
        agent.settings.toolPolicies[tool] = policy
        update(agent)
    }

    public func resetToolPolicies(for agentId: UUID) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn, !agent.settings.toolPolicies.isEmpty else { return }
        agent.settings.toolPolicies = [:]
        update(agent)
    }

}
