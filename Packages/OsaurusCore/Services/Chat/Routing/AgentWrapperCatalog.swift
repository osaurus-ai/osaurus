//
//  AgentWrapperCatalog.swift
//  osaurus
//
//  Every agent a launcher may hand work to is a one-node workflow. For the
//  Orchestrator: each custom agent and teammate's shared agent on its
//  Allowed subagents list, and each built-in helper. For a custom agent
//  with delegation on: the agents on its own Subagents tab, never itself,
//  and no helpers. A wrapper takes a `task` string (plus `continue` to
//  reattach to an agent's earlier session) and runs one `agent` step, so
//  `run_workflow` and the run feed treat agents and workflows alike.
//
//  Wrappers are derived on every read from the agents and the pool, so an
//  agent added, renamed, or removed (or dropped from the pool) changes them
//  at once; the id is stable per agent. They are never stored: the
//  Workflows UI, `osaurus_config`, `osaurus_inspect`, the Architect,
//  pickers, automations, and HTTP/MCP listings read `InstalledWorkflowStore`
//  and never see one. `RoutableWorkflowCatalog` and `run_workflow` are the
//  only readers.
//

import CryptoKit
import Foundation

struct AgentWrapper: Sendable, Equatable {
    /// Stable per agent (`AgentWrapperCatalog.id(forAgent:)`).
    let id: UUID
    /// The agent's id; for a teammate's shared agent, a stable id derived
    /// from its address (`AgentWrapperCatalog.sharedAgentID`).
    let agentID: UUID
    let name: String
    let summary: String
    /// The agent has its own working folder.
    var ownsFolder = false
    /// Set for a teammate's shared agent, which runs on their Mac.
    var workspace: WorkspaceAgentRef? = nil

    var worker: BuiltInWorker? { workspace == nil ? BuiltInWorker.worker(for: agentID) : nil }

    /// Agents and helpers take the same input, so a launcher's model learns
    /// one call shape. Code Mode is the target agent's setting, not an
    /// argument. A helper keeps no session, so only agents take `continue`.
    var doc: RoutableWorkflowDoc {
        var inputs: [RoutableWorkflowDoc.Input] = [
            .init(name: AgentWrapperCatalog.taskInput, type: "string", required: true)
        ]
        if worker == nil {
            inputs.append(.init(name: AgentWrapperCatalog.continueInput, type: "string", required: false))
        }
        return RoutableWorkflowDoc(
            id: id.uuidString, name: name, summary: summary, inputs: inputs, kind: .wrapper, ownsFolder: ownsFolder)
    }

    /// The wrapper as an in-memory install, the shape `WorkflowRunService`
    /// starts. A custom agent's step is bound to the agent by id, and a
    /// shared agent's by address, so a rename or a second agent with the
    /// same name can't redirect it.
    var installed: InstalledWorkflow {
        let task = AgentWrapperCatalog.taskInput
        let resume = AgentWrapperCatalog.continueInput
        let node = AgentWrapperCatalog.nodeID
        let takesContinue = worker == nil
        let spec = AgentNodeSpec(
            agent: name, workspace: workspace, task: "{{input.\(task)}}",
            continueSession: takesContinue ? "{{input.\(resume)}}" : nil)
        var properties: [String: JSONValue] = [
            task: .object([
                "type": .string("string"),
                "description": .string("What to ask \(name), in the user's words."),
            ])
        ]
        var outputProperties: [String: JSONValue] = [
            "text": .object(["type": .string("string")]),
            "needs_input": .object(["type": .string("boolean")]),
        ]
        var output: [String: String] = [
            "text": "{{nodes.\(node).output.text}}",
            "needs_input": "{{nodes.\(node).output.needs_input}}",
        ]
        if takesContinue {
            properties[resume] = .object([
                "type": .string("string"),
                "description": .string(
                    "A `session_id` \(name) returned earlier: reattach to that session (its history intact) "
                        + "for a follow-up or the answer to its NEEDS INPUT question."),
            ])
            outputProperties["session_id"] = .object(["type": .string("string")])
            output["session_id"] = "{{nodes.\(node).output.session_id}}"
            outputProperties["model"] = .object(["type": .array([.string("string"), .string("null")])])
            output["model"] = "{{nodes.\(node).output.model}}"
        }
        let definition = WorkflowDefinition(
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array([.string(task)]),
            ]),
            outputSchema: .object([
                "type": .string("object"),
                "properties": .object(outputProperties),
                "required": .array([.string("text")]),
            ]),
            nodes: [WorkflowNode(id: node, name: name, kind: .agent(spec))],
            output: .object(output))
        let template = Template(id: id, name: name, summary: summary, payload: .workflow(definition))
        let bindings: InstallBindings
        if let workspace {
            bindings = InstallBindings(agents: [spec.requirement.id: workspace.key])
        } else if worker == nil {
            bindings = InstallBindings(agents: [spec.requirement.id: agentID.uuidString])
        } else {
            bindings = InstallBindings()
        }
        return InstalledWorkflow(id: id, template: template, bindings: bindings, orchestratorVisible: true)
    }
}

enum AgentWrapperCatalog {
    static let taskInput = "task"
    static let continueInput = "continue"
    static let nodeID = "agent"

    private static let namespace = UUID(uuidString: "6f1c2a8e-3d4b-5e6f-8a9b-0c1d2e3f4a5b")!

    /// The wrapper id for an agent: a name-based (v5) UUID, the same on
    /// every launch and every Mac.
    static func id(forAgent agentID: UUID) -> UUID {
        nameBased("wrapper:\(agentID.uuidString.lowercased())")
    }

    /// The stand-in agent id for a teammate's shared agent, which has no
    /// id on this Mac. Lowercased, so the address's casing can't fork it.
    static func sharedAgentID(_ ref: WorkspaceAgentRef) -> UUID {
        nameBased("shared:\(ref.key.lowercased())")
    }

    private static func nameBased(_ name: String) -> UUID {
        var bytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        bytes += Array(name.utf8)
        var hash = Array(Insecure.SHA1.hash(data: bytes).prefix(16))
        hash[6] = (hash[6] & 0x0F) | 0x50
        hash[8] = (hash[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]
            ))
    }

    /// A wrapper left out because something else already answers to its
    /// name: a custom agent named like a worker, or an installed workflow
    /// or hosted link named like a wrapper.
    struct Shadowed: Sendable, Equatable {
        enum By: String, Sendable { case agent, workflow }
        /// The name both sides use.
        let name: String
        let by: By
        /// The worker left out, when it is one (a custom agent's wrapper
        /// can only be shadowed by a workflow).
        let worker: BuiltInWorker?

        var row: [String: Any] {
            var row: [String: Any] = ["name": name, "shadowed_by": by.rawValue]
            if let worker { row["worker"] = worker.displayName }
            return row
        }

        var logLine: String {
            let lost = worker.map { "the built-in \($0.displayName) worker" } ?? "the agent wrapper"
            let kept = by == .agent ? "custom agent" : "workflow"
            return "[AgentWrapperCatalog] \(kept) \"\(name)\" shadows \(lost); `run_workflow` \"\(name)\" runs the \(kept)"
        }
    }

    struct Listing: Sendable {
        var wrappers: [AgentWrapper]
        var shadowed: [Shadowed]
        /// Why each helper is or is not offered.
        var helperStatus: [BuiltInWorker: HelperStatus] = [:]
    }

    /// Whether the Orchestrator offers a built-in helper, and if not, why.
    enum HelperStatus: Sendable, Equatable {
        case offered
        /// Switched off in Settings → Orchestrator → Built-in Helpers.
        case off
        /// A teammate on the Allowed subagents list takes its asks.
        case covered(by: String)
        /// A custom agent with the same name answers to it.
        case shadowed(by: String)
    }

    /// A teammate's shared agent as a wrapper candidate: `name` is the
    /// `Name@Workspace` a launcher calls it by.
    struct SharedAgent: Sendable, Equatable {
        let ref: WorkspaceAgentRef
        let name: String
        var summary: String = ""
    }

    /// Wrappers for the agents `launcher` may hand work to (nil or the
    /// Orchestrator: its pool, then the built-in workers; a custom agent:
    /// its Subagents tab while delegation is on, never itself, no workers).
    /// A custom agent whose name a worker uses keeps it; that worker is
    /// left out. So is a worker whose teammate is wrapped (Scout for
    /// Research, Builder for Code): the teammate takes its asks, and the
    /// worker returns once the teammate is gone, or, for Research, once
    /// Scout cannot search. A worker the user switched off is left out.
    static func wrappers(
        agents: [Agent], config: SubagentConfiguration, launcher: Agent? = nil, sharedAgents: [SharedAgent] = []
    ) -> [AgentWrapper] {
        listing(agents: agents, config: config, launcher: launcher, sharedAgents: sharedAgents).wrappers
    }

    /// `wrappers(agents:config:launcher:sharedAgents:)` plus the workers a
    /// custom agent shadows.
    static func listing(
        agents: [Agent], config: SubagentConfiguration, launcher: Agent? = nil, sharedAgents: [SharedAgent] = []
    ) -> Listing {
        let custom = launcher.flatMap { $0.id == Agent.defaultId ? nil : $0 }
        let isDefault = custom == nil
        var superseded: [BuiltInWorker: String] = [:]
        var team = Set<Teammate>()
        var out: [AgentWrapper] = agents.compactMap { agent in
            guard !agent.isBuiltIn, !Agent.isHiddenBuiltIn(agent.id), agent.id != custom?.id,
                AgentNodeExecutor.isAllowed(
                    .local(agent.id, name: agent.name), isDefault: isDefault, config: config,
                    settings: custom?.settings)
            else { return nil }
            let name = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            if let teammate = agent.teammate { team.insert(teammate) }
            if let worker = agent.supersededWorker, superseded[worker] == nil { superseded[worker] = name }
            return AgentWrapper(
                id: id(forAgent: agent.id), agentID: agent.id, name: name, summary: agent.description,
                ownsFolder: agent.workingFolderPath?.isEmpty == false)
        }
        var seenShared = Set<String>()
        for shared in sharedAgents {
            let name = shared.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seenShared.insert(shared.ref.key.lowercased()).inserted,
                AgentNodeExecutor.isAllowed(
                    .workspace(shared.ref, name: name), isDefault: isDefault, config: config,
                    settings: custom?.settings)
            else { continue }
            let agentID = sharedAgentID(shared.ref)
            out.append(
                AgentWrapper(
                    id: id(forAgent: agentID), agentID: agentID, name: name, summary: shared.summary,
                    workspace: shared.ref))
        }
        guard isDefault else { return Listing(wrappers: out, shadowed: []) }
        let taken = Dictionary(out.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { first, _ in first })
        var shadowed: [Shadowed] = []
        var status: [BuiltInWorker: HelperStatus] = [:]
        for worker in BuiltInWorker.allCases {
            guard config.isWorkerEnabled(worker) else {
                status[worker] = .off
                continue
            }
            if let name = taken[worker.displayName.lowercased()] {
                shadowed.append(Shadowed(name: name, by: .agent, worker: worker))
                status[worker] = .shadowed(by: name)
                continue
            }
            if let teammate = superseded[worker] {
                status[worker] = .covered(by: teammate)
                continue
            }
            status[worker] = .offered
            out.append(
                AgentWrapper(
                    id: id(forAgent: worker.agentId), agentID: worker.agentId, name: worker.displayName,
                    summary: worker.summary(beside: team)))
        }
        return Listing(wrappers: out, shadowed: shadowed, helperStatus: status)
    }

    /// The live wrappers `launcher` may run.
    @MainActor
    static func live(launcher: UUID = Agent.defaultId) -> [AgentWrapper] { liveListing(launcher: launcher).wrappers }

    @MainActor
    static func liveListing(launcher: UUID = Agent.defaultId) -> Listing {
        let manager = AgentManager.shared
        let custom = launcher == Agent.defaultId ? nil : manager.agent(for: launcher)
        // An unknown launcher (deleted, never saved) is not the Orchestrator.
        if launcher != Agent.defaultId, custom == nil { return Listing(wrappers: [], shadowed: []) }
        return listing(
            agents: manager.agents, config: SubagentConfigurationStore.snapshot(),
            launcher: custom, sharedAgents: liveSharedAgents())
    }

    /// Every teammate's agent shared with this Mac, named `Name@Workspace`
    /// the way a launcher's prompt lists it (`SpawnWorkspaceAgentDescriptor`).
    @MainActor
    static func liveSharedAgents() -> [SharedAgent] {
        let roster = WorkspaceRosterStore.shared
        return AgentTargetResolver.liveSharedAgents().map { entry in
            let ref = entry.ref
            let description = roster.agent(forAddress: ref.agentAddress, workspaceId: ref.workspaceId)?
                .description?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = AgentTargetResolver.displayName(for: ref)
            let workspace = AgentTargetResolver.workspaceName(for: ref) ?? ""
            return SharedAgent(
                ref: ref, name: workspace.isEmpty ? name : "\(name)@\(workspace)", summary: description ?? "")
        }
    }

    /// Logs each shadowing once per process, when it first appears.
    @MainActor private static var loggedShadows: Set<String> = []

    @MainActor
    static func logNewShadows(_ shadowed: [Shadowed]) {
        for entry in shadowed where loggedShadows.insert("\(entry.by.rawValue):\(entry.name.lowercased())").inserted {
            print(entry.logLine)
        }
    }

    /// The wrapper `run_workflow` names: exact name first, then a
    /// case-insensitive match.
    @MainActor
    static func wrapper(named key: String, launcher: UUID = Agent.defaultId) -> AgentWrapper? {
        let all = live(launcher: launcher)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.first { $0.name == trimmed }
            ?? all.first { $0.name.compare(trimmed, options: .caseInsensitive) == .orderedSame }
    }

    /// Whether `id` names a wrapper (current or past: the id is derived
    /// from an agent id, so this checks every agent this Mac knows, every
    /// shared agent on a loaded roster, and every worker).
    @MainActor
    static func isWrapperID(_ id: UUID) -> Bool {
        BuiltInWorker.allCases.contains { Self.id(forAgent: $0.agentId) == id }
            || AgentManager.shared.agents.contains { Self.id(forAgent: $0.id) == id }
            || AgentTargetResolver.liveSharedAgents().contains { Self.id(forAgent: sharedAgentID($0.ref)) == id }
    }

    /// Why a config document's workflow reference (an agent's `workflows`, an
    /// automation's `workflow`) cannot be `raw`; nil when `raw` names no
    /// wrapper. Checked only once `raw` matched no installed workflow.
    @MainActor
    static func configRefusal(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWrapper = UUID(uuidString: trimmed).map(isWrapperID) ?? (wrapper(named: trimmed) != nil)
        guard isWrapper else { return nil }
        return "`\(trimmed)` is an agent Osaurus hands work to, not an installed workflow; "
            + "only installed workflows can be used here."
    }
}
