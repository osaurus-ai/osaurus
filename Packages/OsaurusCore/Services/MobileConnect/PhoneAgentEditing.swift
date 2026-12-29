//
//  PhoneAgentEditing.swift
//  osaurus
//
//  The agent settings the user's iPhone can read and change, through Sync
//  (`SyncManageFeed`, docs/SYNC_MOBILE_CONTRACT.md) and, for one more
//  release, the paired phone's HTTP routes (docs/MOBILE_PROTOCOL.md
//  §13.2–§13.4, §14.11): name, description and prompt; the Tools, Memory,
//  Web Search and Autonomous Execution switches; temperature and max tokens;
//  deleting the agent; which of its plugin and MCP tools it may use; and the
//  Tools window's three presets.
//
//  Custom agents only. The Orchestrator's settings live in the Mac's
//  Orchestrator settings, and a built-in agent can't be deleted.
//
//  Every change goes through the same AgentManager calls the Mac's own
//  editor makes, so the Mac's rules (and the sandbox booting when
//  Autonomous Execution turns on) apply to the phone's edits too.
//

import Foundation

// Not main-actor as a whole: its value types are encoded and decoded off it.
enum PhoneAgentEditing {

    /// What the iPhone shows and changes for one agent.
    struct Settings: Codable, Equatable {
        let tools_enabled: Bool
        let memory_enabled: Bool
        let web_search_enabled: Bool
        let autonomous_exec_enabled: Bool
        /// False where this Mac can't run the sandbox: the switch can't
        /// turn on.
        let autonomous_exec_available: Bool
        /// Nil uses the model's own default.
        let temperature: Float?
        let max_tokens: Int?
    }

    enum EditError: Error, Equatable {
        /// Unknown, or built-in (the Orchestrator).
        case notEditable
        case badRequest(String)
        case sandboxUnavailable
        /// Shared to a workspace: teammates would keep a row nobody can reach.
        case sharedInWorkspace
        /// The agent the phone's Secure Channel (and relay tunnel) runs
        /// through: deleting it would cut the phone off.
        case connectionAgent
        /// The Mac's plugin and MCP tools haven't loaded, so the agent's
        /// own list can't be started yet.
        case toolsLoading
        /// Turning on an ability that needs Tools while the agent's Tools is off, as the Mac's switches refuse.
        case toolsOff
        /// No installed or teammate workflow by that id.
        case workflowNotFound

        /// `(status, error code, message)` for the reply.
        var reply: (status: Int, code: String, message: String) {
            switch self {
            case .notEditable:
                return (403, "agent_not_editable", "Only your own agents can be changed from your iPhone.")
            case .badRequest(let message):
                return (400, "bad_request", message)
            case .sandboxUnavailable:
                return (409, "sandbox_unavailable", "This Mac can't run the sandbox.")
            case .sharedInWorkspace:
                return (409, "agent_shared", "Unshare this agent from its workspace on your Mac before deleting it.")
            case .toolsLoading:
                return (409, "tools_loading", "Your Mac is still loading its tools. Try again in a moment.")
            case .toolsOff:
                return (409, "tools_off", "Turn on Tools for this agent first.")
            case .workflowNotFound:
                return (404, "workflow_not_found", "That workflow isn't on this Mac.")
            case .connectionAgent:
                return (
                    409,
                    "agent_in_use",
                    "Your phone is connected to your Mac through this agent. Delete it on your Mac instead."
                )
            }
        }
    }

    /// A value to set, or `.clear` to go back to the model's default (JSON
    /// `null`). A field the body leaves out is not touched.
    enum Field<Value: Equatable>: Equatable {
        case set(Value)
        case clear
    }

    struct Patch: Equatable {
        var name: String?
        var description: String?
        var systemPrompt: String?
        var toolsEnabled: Bool?
        var memoryEnabled: Bool?
        var webSearchEnabled: Bool?
        var autonomousExecEnabled: Bool?
        var temperature: Field<Float>?
        var maxTokens: Field<Int>?

        var isEmpty: Bool { self == Patch() }
    }

    static let temperatureRange: ClosedRange<Float> = 0...2
    static let maxTokensRange: ClosedRange<Int> = 1...1_000_000

    // MARK: Reading

    /// Nil for a built-in agent, whose settings the phone doesn't edit.
    @MainActor
    static func settings(for agent: Agent) -> Settings? {
        guard !agent.isBuiltIn else { return nil }
        let manager = AgentManager.shared
        return Settings(
            tools_enabled: agent.toolsEnabled,
            memory_enabled: agent.memoryEnabled,
            web_search_enabled: agent.settings.webSearchEnabled,
            autonomous_exec_enabled: manager.effectiveAutonomousExec(for: agent.id)?.enabled ?? false,
            autonomous_exec_available: SandboxManager.State.shared.availability.isAvailable,
            temperature: agent.temperature,
            max_tokens: agent.maxTokens
        )
    }

    // MARK: Editing

    /// Applies `patch` to a custom agent as the Mac's editor would.
    @MainActor
    static func apply(_ patch: Patch, to agentId: UUID) async throws {
        let manager = AgentManager.shared
        guard var agent = manager.agent(for: agentId), !agent.isBuiltIn else { throw EditError.notEditable }
        if patch.autonomousExecEnabled == true, !SandboxManager.State.shared.availability.isAvailable {
            throw EditError.sandboxUnavailable
        }
        if let name = patch.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw EditError.badRequest("name must not be empty") }
            agent.name = String(trimmed.prefix(80))
        }
        if let description = patch.description {
            agent.description = AgentDescriptionPolicy.normalized(description)
        }
        if let prompt = patch.systemPrompt { agent.systemPrompt = prompt }
        if let tools = patch.toolsEnabled { agent.toolsEnabled = tools }
        if let memory = patch.memoryEnabled { agent.memoryEnabled = memory }
        if let webSearch = patch.webSearchEnabled { agent.settings.webSearchEnabled = webSearch }
        switch patch.temperature {
        case .set(let value): agent.temperature = value
        case .clear: agent.temperature = nil
        case nil: break
        }
        switch patch.maxTokens {
        case .set(let value): agent.maxTokens = value
        case .clear: agent.maxTokens = nil
        case nil: break
        }
        manager.update(agent)
        // Last, through the call that also boots the sandbox when it turns on:
        // started, not waited for, as a cold boot outlives the request.
        if let enabled = patch.autonomousExecEnabled {
            var config = manager.effectiveAutonomousExec(for: agentId) ?? .default
            if config.enabled != enabled {
                config.enabled = enabled
                try await manager.updateAutonomousExec(config, for: agentId, waitForSandbox: false)
            }
        }
    }

    /// Deletes a custom agent as the Mac's Delete Agent does, refusing one
    /// still shared to a workspace as the Mac does, and the one the phone
    /// is connected through (`connectedThrough`, its Secure Channel's
    /// address): with it gone the phone has no channel or relay tunnel left
    /// to reach the Mac by. False when the delete itself fails.
    @MainActor
    static func delete(_ agentId: UUID, connectedThrough: String? = nil) async throws -> Bool {
        guard let agent = AgentManager.shared.agent(for: agentId), !agent.isBuiltIn else {
            throw EditError.notEditable
        }
        if let connectedThrough, agent.agentAddress?.lowercased() == connectedThrough.lowercased() {
            throw EditError.connectionAgent
        }
        if let address = agent.agentAddress,
            !WorkspaceRosterStore.shared.workspacesSharing(agentAddress: address).isEmpty
        {
            throw EditError.sharedInWorkspace
        }
        return await AgentManager.shared.delete(id: agentId).deleted
    }

    // MARK: Tools

    /// The Tools window's presets. Built-in tools can't be picked one by
    /// one: they follow the agent's own switches while Tools is on.
    enum ToolPreset: String {
        /// Every plugin and MCP tool on.
        case all
        /// Only the built-in tools: every plugin and MCP tool off.
        case essential
        /// Nothing: the agent's Tools switch off.
        case none
    }

    /// Built-in and runtime-managed tools: always loaded, not chosen per
    /// agent.
    @MainActor
    static func isBuiltInTool(_ name: String) -> Bool {
        let registry = ToolRegistry.shared
        return registry.builtInToolNames.contains(name) || registry.runtimeManagedToolNames.contains(name)
    }

    /// Whether the agent has the tool on. Built-ins follow its switches: on
    /// while its Tools switch is, and an Apple app's tools only when that
    /// app is on in its Abilities. A plugin or MCP tool is on unless the
    /// agent's own list leaves it out (no list yet means every tool, as on
    /// the Mac); that list is kept while Tools is off, so it shows as is.
    @MainActor
    static func agentHasTool(_ name: String, agent: Agent) -> Bool {
        if let app = AppleApp.app(forTool: name) {
            return agent.toolsEnabled
                && AgentManager.shared.effectiveCapabilities(for: agent.id).enabledAppleApps.contains(app)
        }
        if isBuiltInTool(name) { return agent.toolsEnabled }
        guard let allowed = AgentManager.shared.effectiveEnabledToolNames(for: agent.id) else { return true }
        return allowed.contains(name)
    }

    /// Turns one plugin or MCP tool on or off for the agent alone.
    @MainActor
    static func setTool(_ name: String, enabled: Bool, for agentId: UUID) throws {
        let manager = AgentManager.shared
        guard let agent = manager.agent(for: agentId), !agent.isBuiltIn else { throw EditError.notEditable }
        guard !isBuiltInTool(name) else {
            throw EditError.badRequest("Built-in tools follow the agent's own switches")
        }
        seedToolListIfNeeded(for: agentId)
        // Still no list: the Mac has no plugin or MCP tools loaded yet to
        // seed it with. Writing one now would leave just this tool, and turn
        // every other off once they load; the Mac's own picker refuses too.
        guard let current = manager.effectiveEnabledToolNames(for: agentId) else {
            throw EditError.toolsLoading
        }
        var names = Set(current)
        if enabled { names.insert(name) } else { names.remove(name) }
        manager.updateEnabledToolNames(names.sorted(), for: agentId)
    }

    enum ToolChangeError: Error, Equatable {
        case toolNotFound
        /// No field, or a policy that isn't `auto`, `ask` or `deny`.
        case badRequest
        case edit(EditError)
    }

    /// One tool change as the Tools catalog makes it: `enabled` and `policy`
    /// are Mac-wide, `agentEnabled` is the agent's own choice. The agent's
    /// change goes first, so a refusal leaves the Mac-wide settings alone.
    /// Answers with the tool's row.
    @MainActor
    static func changeTool(
        _ name: String,
        agentId: UUID?,
        enabled: Bool?,
        agentEnabled: Bool?,
        policy rawPolicy: String?
    ) throws -> HTTPHandler.AgentToolDTO {
        guard enabled != nil || agentEnabled != nil || rawPolicy != nil else { throw ToolChangeError.badRequest }
        var policy: ToolPermissionPolicy?
        if let rawPolicy {
            guard let parsed = ToolPermissionPolicy(rawValue: rawPolicy) else { throw ToolChangeError.badRequest }
            policy = parsed
        }
        let registry = ToolRegistry.shared
        guard registry.isRegistered(name) else { throw ToolChangeError.toolNotFound }
        if let agentEnabled {
            guard let agentId else { throw ToolChangeError.edit(.notEditable) }
            do {
                try setTool(name, enabled: agentEnabled, for: agentId)
            } catch let error as EditError {
                throw ToolChangeError.edit(error)
            }
        }
        if let enabled { registry.setEnabled(enabled, for: name) }
        if let policy { registry.setPolicy(policy, for: name) }
        guard let entry = registry.listTools().first(where: { $0.name == name }) else {
            throw ToolChangeError.toolNotFound
        }
        return HTTPHandler.agentToolDTO(for: entry, agent: agentId.flatMap { AgentManager.shared.agent(for: $0) })
    }

    @MainActor
    static func apply(_ preset: ToolPreset, to agentId: UUID) throws {
        let manager = AgentManager.shared
        guard var agent = manager.agent(for: agentId), !agent.isBuiltIn else { throw EditError.notEditable }
        switch preset {
        case .all, .essential:
            if !agent.toolsEnabled {
                agent.toolsEnabled = true
                manager.update(agent)
            }
            let names = preset == .all ? ToolRegistry.shared.listDynamicTools().map(\.name) : []
            manager.updateEnabledToolNames(names, for: agentId)
        case .none:
            // The agent's own list stays, so turning Tools back on restores it.
            agent.toolsEnabled = false
            manager.update(agent)
        }
    }

    /// The agent's list starts as every tool the Mac has, the first time one
    /// is turned off, as the Mac's own picker seeds it.
    @MainActor
    private static func seedToolListIfNeeded(for agentId: UUID) {
        let names = ToolRegistry.shared.listDynamicTools().map(\.name)
        guard !names.isEmpty else { return }
        AgentManager.shared.seedEnabledCapabilitiesIfNeeded(for: agentId, defaultToolNames: names)
    }

    // MARK: Abilities (Sync, `agent_abilities`)

    /// Which workflows a custom agent may call, and its calls; nil for a built-in agent.
    @MainActor
    static func abilities(for agent: Agent) -> SyncDeviceFeedContract.AgentAbilities? {
        guard !agent.isBuiltIn else { return nil }
        let calls = AgentCallPolicy.shared
        return SyncDeviceFeedContract.AgentAbilities(
            workflows: agent.settings.enabledWorkflowIDs.map { $0.uuidString.lowercased() },
            phoneCalls: calls.callsEnabled(agent.id),
            callYou: calls.isAllowed(agent.id),
            callsPerDay: calls.state.dailyCap(for: agent.id),
            callsPerDayMin: AgentCallPolicy.dailyCapRange.lowerBound,
            callsPerDayMax: AgentCallPolicy.dailyCapRange.upperBound
        )
    }

    /// Lets a custom agent call one workflow, or stops it, as Abilities → Workflows' switch does. Only a workflow
    /// installed on this Mac or added from a workspace; the Mac's switch needs neither Tools nor anything else.
    @MainActor
    static func setWorkflow(_ workflowId: UUID, enabled: Bool, for agentId: UUID) throws {
        let manager = AgentManager.shared
        guard let agent = manager.agent(for: agentId), !agent.isBuiltIn else { throw EditError.notEditable }
        var ids = agent.settings.enabledWorkflowIDs
        if enabled {
            let known =
                InstalledWorkflowStore.shared.workflows.contains { $0.id == workflowId }
                || HostedWorkflowLinkStore.shared.links.contains { $0.id == workflowId }
            guard known else { throw EditError.workflowNotFound }
            guard !ids.contains(workflowId) else { return }
            ids.append(workflowId)
        } else {
            // Turning off needs no lookup: a workflow removed since still leaves the list.
            ids.removeAll { $0 == workflowId }
        }
        manager.updateEnabledWorkflowIDs(ids, for: agentId)
    }

    /// A custom agent's Phone Calls, Call You and Calls a Day, with the Mac's rules: turning either switch on needs
    /// Tools, Call You needs Phone Calls, and turning Phone Calls off cancels the calls the agent arranged.
    @MainActor
    static func setCalls(
        phoneCalls: Bool?,
        callYou: Bool?,
        callsPerDay: Int?,
        for agentId: UUID
    ) throws {
        guard let agent = AgentManager.shared.agent(for: agentId), !agent.isBuiltIn else {
            throw EditError.notEditable
        }
        guard phoneCalls != nil || callYou != nil || callsPerDay != nil else {
            throw EditError.badRequest("Nothing to change")
        }
        let range = AgentCallPolicy.dailyCapRange
        if let callsPerDay, !range.contains(callsPerDay) {
            throw EditError.badRequest("callsPerDay must be from \(range.lowerBound) to \(range.upperBound)")
        }
        let calls = AgentCallPolicy.shared
        if phoneCalls == true || callYou == true, !agent.toolsEnabled { throw EditError.toolsOff }
        if callYou == true, !(phoneCalls ?? calls.callsEnabled(agentId)) {
            throw EditError.badRequest("Turn on Phone Calls first")
        }
        if let phoneCalls, phoneCalls != calls.callsEnabled(agentId) {
            calls.setCallsEnabled(phoneCalls, agentId: agentId, nowMs: SyncHostedRunContract.nowMs())
        }
        if let callYou, callYou != calls.isAllowed(agentId) { calls.setAllowed(callYou, agentId: agentId) }
        if let callsPerDay { calls.setDailyCap(callsPerDay, agentId: agentId) }
    }
}
