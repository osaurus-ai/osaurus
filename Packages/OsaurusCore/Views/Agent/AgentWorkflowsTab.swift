//
//  AgentWorkflowsTab.swift
//  osaurus
//
//  Agents ▸ (custom agent) ▸ Abilities ▸ Workflows: which installed
//  workflows this agent can call. Each enabled workflow becomes a
//  `workflow_<slug>` tool whose arguments are the workflow's input schema.
//  Workflows are installed for every agent; this only grants access. When
//  the agent calls one, its own keys override the shared ones. Workflows
//  added from a workspace that run on a teammate's Mac list here too, on
//  the same terms.
//
//  Access is opt-in one workflow at a time. A workflow can spend money,
//  send messages or change files, so there is no auto-discover and no
//  "turn all on": a newly installed workflow stays off for every agent.
//

import SwiftUI

struct AgentWorkflowsTab: View {
    let agentId: UUID

    @Environment(\.theme) private var theme
    @ObservedObject private var store = InstalledWorkflowStore.shared
    @ObservedObject private var agents = AgentManager.shared
    @ObservedObject private var links = HostedWorkflowLinkStore.shared

    @State private var searchText = ""
    @State private var filter: Filter = .all

    enum Filter: CaseIterable, Identifiable {
        case all, on

        var id: Self { self }

        var label: String {
            switch self {
            case .all: return L("All")
            case .on: return L("On")
            }
        }
    }

    private var enabled: Set<UUID> {
        Set(agents.agent(for: agentId)?.settings.enabledWorkflowIDs ?? [])
    }

    private var totalCount: Int { store.workflows.count + links.links.count }

    private var enabledCount: Int {
        let ids = enabled
        return store.workflows.filter { ids.contains($0.id) }.count + links.links.filter { ids.contains($0.id) }.count
    }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func isListed(id: UUID, searchText: String) -> Bool {
        if filter == .on, !enabled.contains(id) { return false }
        return query.isEmpty || SearchService.matches(query: query, in: searchText)
    }

    private var listedWorkflows: [InstalledWorkflow] {
        store.workflows.filter { w in
            isListed(id: w.id, searchText: [w.searchText, w.toolName, w.summary ?? ""].joined(separator: " "))
        }
    }

    private var listedLinks: [HostedWorkflowLink] {
        links.links.filter { link in
            isListed(id: link.id, searchText: [link.name, link.toolName, link.summary ?? "", link.hostLabel].joined(separator: " "))
        }
    }

    var body: some View {
        if totalCount == 0 {
            SettingsSection(title: "Workflows", subtitle: Self.scopeNote) {
                SettingsEmptyState(
                    inline: "flowchart",
                    title: "No workflows installed yet.",
                    action: .init(title: L("Browse Workflows"), icon: "") {
                        ManagementStateManager.shared.selectedTab = .workflows
                    }
                )
            }
            .settingsLandingAnchor("agents.workflows")
        } else {
            header
                .settingsLandingAnchor("agents.workflows")
            lists
        }
    }

    static let scopeNote =
        "This agent can call only the workflows you turn on here. Workflows are never auto-discovered, so a new one stays off until you turn it on."

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(spacing: theme.space.s8) {
                SearchField(text: $searchText, placeholder: "Search workflows", fillsAvailableWidth: true)
                ForEach(Filter.allCases) { option in
                    FilterChip(
                        option.label, count: option == .all ? totalCount : enabledCount, isSelected: filter == option
                    ) { filter = option }
                }
            }
            Text(LocalizedStringKey(Self.scopeNote), bundle: .module)
                .font(SettingsFont.caption)
                .foregroundColor(theme.isDark ? theme.text.tertiary : theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Lists

    @ViewBuilder
    private var lists: some View {
        let installed = listedWorkflows
        let hosted = listedLinks
        if installed.isEmpty && hosted.isEmpty {
            filteredEmptyState
        } else {
            if !installed.isEmpty {
                SettingsSection(
                    title: "On This Mac",
                    subtitle: "Runs here, with this agent's own keys first, then the shared ones."
                ) {
                    ForEach(installed) { workflow in
                        SettingsAbilityRow(
                            title: workflow.name,
                            description: workflow.summary ?? "",
                            icon: "flowchart",
                            isOn: binding(for: workflow.id),
                            pausedNote: pausedNote(workflow),
                            onPausedNoteTap: workflow.needsSetup
                                ? nil
                                : {
                                    CredentialRegistry.shared.focusAgentId = agentId
                                    ManagementStateManager.shared.selectedTab = .keys
                                },
                            verbatim: true
                        ) {
                            toolLine(workflow.toolName)
                        }
                    }
                }
            }
            if !hosted.isEmpty {
                SettingsSection(
                    title: "On Teammates' Macs",
                    subtitle: "Each run goes to its owner's Mac, waits for their approval, and uses their keys."
                ) {
                    ForEach(hosted) { link in
                        SettingsAbilityRow(
                            title: link.name,
                            description: L("Runs on \(link.hostLabel)"),
                            icon: "person.2",
                            isOn: binding(for: link.id),
                            verbatim: true
                        ) {
                            toolLine(link.toolName)
                        }
                    }
                }
            }
        }
    }

    /// The tool name the model sees and what its definition costs in context.
    private func toolLine(_ toolName: String) -> some View {
        let tokens = ToolRegistry.shared.totalEstimatedTokens(
            for: ToolRegistry.shared.specs(forTools: [toolName]))
        return HStack(spacing: theme.space.s6) {
            Text(verbatim: toolName)
            if tokens > 0 {
                Text(verbatim: "·")
                Text("~\(tokens) tokens", bundle: .module)
            }
        }
        .font(SettingsFont.monoSmall)
        .foregroundColor(theme.text.tertiary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var filteredEmptyState: some View {
        Group {
            if !query.isEmpty {
                SettingsEmptyState(
                    inline: "magnifyingglass",
                    title: L("No workflows match “\(query)”"),
                    hint: "Try a different name.",
                    secondaryAction: .init(title: L("Clear Search"), icon: "", handler: { searchText = "" })
                )
            } else {
                SettingsEmptyState(
                    inline: "flowchart",
                    title: "No workflows on yet",
                    hint: "Switch to All and turn on the workflows this agent may call.",
                    secondaryAction: .init(title: L("Show All Workflows"), icon: "", handler: { filter = .all })
                )
            }
        }
    }

    // MARK: - State

    /// Setup the workflow lacks, else keys this agent has no value for
    /// (neither its own nor a shared one).
    private func pausedNote(_ workflow: InstalledWorkflow) -> String? {
        if workflow.needsSetup { return L("Needs setup") }
        let missing = WorkflowCredentials.missingKeys(workflow, agentId: agentId)
        return missing.isEmpty ? nil : L("Missing keys: \(missing.joined(separator: ", "))")
    }

    private func binding(for workflowID: UUID) -> Binding<Bool> {
        Binding(
            get: { enabled.contains(workflowID) },
            set: { isOn in
                var ids = agents.agent(for: agentId)?.settings.enabledWorkflowIDs ?? []
                if isOn {
                    if !ids.contains(workflowID) { ids.append(workflowID) }
                } else {
                    ids.removeAll { $0 == workflowID }
                }
                agents.updateEnabledWorkflowIDs(ids, for: agentId)
            }
        )
    }
}
