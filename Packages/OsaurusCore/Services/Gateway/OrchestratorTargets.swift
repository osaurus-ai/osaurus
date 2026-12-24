//
//  OrchestratorTargets.swift
//  osaurus
//
//  What the agent-mode Orchestrator can hand work to, as capability index
//  entries: its agents and the built-in helpers, installed workflows, and
//  the Architect for building one. The Files helper is left out, because in
//  agent mode the Orchestrator works on files itself.
//

import Foundation

@MainActor
enum OrchestratorTargets {
    nonisolated static let architectName = "Architect"

    /// The agents and helpers `run_workflow` accepts, by name.
    static func agents() -> [AgentWrapper] {
        guard CapabilityIndexScope.includesTeam else { return [] }
        return AgentWrapperCatalog.live().filter { $0.worker != .files }
    }

    static func entries() -> [CapabilityEntry] {
        let workflows = InstalledWorkflowStore.shared.orchestratorVisible.map {
            CapabilityEntry(
                name: $0.name, kind: .workflow, useWhen: $0.summary ?? "",
                parameters: WorkflowTool.parameters(for: $0.definition.inputSchema), backing: .workflow($0.id))
        }
        let hosted = HostedWorkflowLinkStore.shared.orchestratorVisible.map {
            CapabilityEntry(
                name: $0.name, kind: .workflow, useWhen: $0.summary ?? "",
                parameters: WorkflowTool.parameters(for: $0.inputs), backing: .hostedWorkflow($0.id))
        }
        let agents = agents().map {
            CapabilityEntry(
                name: $0.name, kind: .agent, useWhen: $0.summary,
                parameters: RunWorkflowTool.delegationInput, backing: .agent)
        }
        let architect = CapabilityEntry(
            name: architectName, kind: .agent,
            useWhen: "The user asks for a workflow, or agrees to save work that will recur as one.",
            parameters: ToolRegistry.shared.specs(forTools: [ArchitectHandoffTool.toolName]).first?.function.parameters,
            backing: .architect)
        return workflows + hosted + agents + [architect]
    }

    /// An installed workflow's steps, for `describe`.
    static func steps(ofWorkflow id: UUID) -> [String]? {
        InstalledWorkflowStore.shared.workflow(id: id)?.definition.nodes.map {
            "\($0.id) (\($0.kind.map(WorkflowDiscoverTool.kindName) ?? "placeholder"))"
        }
    }
}
