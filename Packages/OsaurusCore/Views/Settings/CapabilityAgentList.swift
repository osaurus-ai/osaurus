//
//  CapabilityAgentList.swift
//  osaurus
//
//  The per-agent lists on the Browser Use and Computer Use pages: one row
//  per custom agent with a switch (or another control) bound to the same
//  `AgentSettings` field as the agent's Abilities → Subagents card, so a
//  capability can be turned on where it is explained.
//

import SwiftUI

extension AgentManager {
    /// Edits one custom agent's settings and saves it.
    func updateSettings(of agentId: UUID, _ edit: (inout AgentSettings) -> Void) {
        guard var agent = agent(for: agentId), !agent.isBuiltIn else { return }
        edit(&agent.settings)
        update(agent)
    }
}

/// An agent's avatar, name and description, with a trailing control.
struct CapabilityAgentRow<Trailing: View>: View {
    let agent: Agent
    /// Replaces the agent's own description, for a status line.
    var note: String?
    @ViewBuilder let trailing: Trailing

    var body: some View {
        SettingsRow(
            title: agent.name.isEmpty ? L("Untitled Agent") : agent.name,
            description: note ?? agent.description,
            verbatimTitle: true,
            verbatimDescription: true,
            leading: {
                AgentPickerAvatar(
                    name: agent.name,
                    art: .agent(mascotId: agent.avatar, customImageURL: agent.customAvatarURL)
                )
            },
            trailing: { trailing }
        )
    }
}

/// One point of a capability page's "How It Works" group.
struct CapabilityExplainerRow: View {
    let icon: String
    let title: String
    let text: String
    var tint: Color?

    var body: some View {
        SettingsRow(
            title: title,
            description: text,
            leading: { SettingsIconTile(icon: icon, tint: tint) },
            trailing: { EmptyView() }
        )
    }
}

/// The "Agents" section of a capability page: a switch per custom agent for
/// `flag`, with a count of how many have it on.
struct CapabilityAgentToggles: View {
    @ObservedObject private var agentManager = AgentManager.shared

    let flag: SubagentCapability.PerAgentFlag
    /// Already localized.
    let subtitle: String
    /// Already localized; shown when there are no custom agents.
    let emptyHint: String

    private var agents: [Agent] { agentManager.agents.filter { !$0.isBuiltIn } }

    var body: some View {
        let enabledCount = agents.filter { flag.read(from: $0.settings) }.count
        SettingsSection(
            title: "Agents",
            caption: agents.isEmpty ? nil : String(format: L("%lld of %lld on"), enabledCount, agents.count),
            subtitle: subtitle
        ) {
            if agents.isEmpty {
                SettingsEmptyState(inline: "person.2", title: "No custom agents yet", hint: emptyHint)
            } else {
                ForEach(agents) { agent in
                    CapabilityAgentRow(
                        agent: agent,
                        note: agent.toolsEnabled
                            ? nil : L("Tools are off for this agent, so it can't use this until they're turned on.")
                    ) {
                        Toggle("", isOn: binding(for: agent.id))
                            .settingsSwitch()
                    }
                }
            }
        }
    }

    private func binding(for agentId: UUID) -> Binding<Bool> {
        Binding(
            get: { agentManager.agent(for: agentId).map { flag.read(from: $0.settings) } ?? false },
            set: { isOn in
                agentManager.updateSettings(of: agentId) { settings in
                    flag.write(isOn, into: &settings)
                    // The agent editor drops the ceiling with the capability.
                    if flag == .computerUse, !isOn { settings.computerUseCeiling = nil }
                }
            }
        )
    }
}

// MARK: - Computer Use per-agent settings

/// Custom agents with Computer Use on: the only ones its per-agent settings
/// affect.
@MainActor
private func computerUseAgents(_ manager: AgentManager) -> [Agent] {
    manager.agents.filter { !$0.isBuiltIn && $0.settings.computerUseEnabled }
}

private struct NoComputerUseAgents: View {
    var body: some View {
        SettingsEmptyState(
            inline: "person.2",
            title: "No agents use Computer Use yet",
            hint: "Turn it on for an agent on the Computer Use page."
        )
    }
}

/// Computer Use → Autonomy → Agent Ceilings: caps how far each agent can act
/// regardless of the global level (strictest wins), as "At most <preset>";
/// "No ceiling" stores nil.
struct ComputerUseAgentCeilings: View {
    @ObservedObject private var agentManager = AgentManager.shared

    var body: some View {
        let agents = computerUseAgents(agentManager)
        SettingsSection(
            title: "Agent Ceilings",
            subtitle: L(
                "Hold an agent below the level above. A ceiling can only make an agent more careful, never less."
            )
        ) {
            if agents.isEmpty {
                NoComputerUseAgents()
            } else {
                ForEach(agents) { agent in
                    CapabilityAgentRow(agent: agent) {
                        ceilingPicker(agent.id, ceiling: agent.settings.computerUseCeiling)
                    }
                }
            }
        }
    }

    private func ceilingPicker(_ agentId: UUID, ceiling: AutonomyCeiling?) -> some View {
        SettingsMenuPicker(
            selection: Binding<AutonomyPreset?>(
                get: { agentManager.agent(for: agentId)?.settings.computerUseCeiling?.matchingPreset },
                set: { preset in
                    agentManager.updateSettings(of: agentId) {
                        $0.computerUseCeiling = preset.map { AutonomyCeiling.cappedAt($0) }
                    }
                }
            )
        ) {
            if ceiling != nil, ceiling?.matchingPreset == nil {
                Text("Custom", bundle: .module).tag(AutonomyPreset?.none)
            } else {
                Text("No ceiling", bundle: .module).tag(AutonomyPreset?.none)
            }
            Divider()
            ForEach(AutonomyPreset.allCases) { preset in
                Text(String(format: L("At most: %@"), preset.displayLabel)).tag(AutonomyPreset?.some(preset))
            }
        }
    }
}

/// Computer Use → Screen Context → Agents: which agents start each chat with
/// a screen snapshot. On by default once Computer Use is on.
struct ScreenContextAgentToggles: View {
    @ObservedObject private var agentManager = AgentManager.shared

    var body: some View {
        let agents = computerUseAgents(agentManager)
        SettingsSection(
            title: "Agents",
            subtitle: L(
                "Choose which agents start each chat with a snapshot of your open windows and focused field. On by default once Computer Use is on."
            )
        ) {
            if agents.isEmpty {
                NoComputerUseAgents()
            } else {
                ForEach(agents) { agent in
                    CapabilityAgentRow(agent: agent) {
                        Toggle("", isOn: binding(for: agent.id))
                            .settingsSwitch()
                    }
                }
            }
        }
    }

    private func binding(for agentId: UUID) -> Binding<Bool> {
        Binding(
            get: { agentManager.agent(for: agentId)?.settings.screenContextEnabled ?? false },
            set: { isOn in
                agentManager.updateSettings(of: agentId) { $0.screenContextEnabled = isOn }
            }
        )
    }
}
