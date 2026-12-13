//
//  AgentSkillAllowListCard.swift
//  osaurus
//
//  The per-agent skill allow-list (`Agent.skillNames`, `agents[].skills`)
//  as a row of Abilities → Tools → Tool Settings. Off: the agent sees every installed skill. On:
//  only the ticked ones, in the prompt manifest, `capabilities_load` and
//  slash commands. Entries for skills not installed here stay on the list
//  and are flagged, so a bundle's agent picks its skill up once it lands.
//
//  The chooser groups skills by pack and by the collection they were added
//  from. Ticking a group lists the group itself (`pack:<id>`,
//  `collection:owner/repo`), so skills added to it later are included.
//

import SwiftUI

struct AgentSkillAllowListCard: View {
    let agentId: UUID

    @Environment(\.theme) private var theme
    @ObservedObject private var agentManager = AgentManager.shared
    @State private var showingPicker = false
    @State private var query = ""
    @State private var expanded: Set<String> = []

    private var agent: Agent? { agentManager.agent(for: agentId) }

    private var installed: [Skill] {
        SkillManager.shared.skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var isLimited: Bool { agent?.skillNames != nil }

    private var summary: String {
        guard let agent, let names = agent.skillNames else {
            return L("Off: the agent can use every installed skill.")
        }
        let allowed = installed.filter { agent.allowsSkill($0) }.count
        let missing = agent.missingAllowListedSkills(in: installed).count
        var text = L("\(allowed) of \(installed.count) skills.")
        if names.isEmpty { text = L("No skills: the agent cannot load any.") }
        if missing > 0 { text += " " + L("\(missing) not installed.") }
        return text
    }

    var body: some View {
        SettingsRow(
            title: "Limit to selected skills",
            description: summary,
            anchorId: "agents.skills",
            verbatimDescription: true
        ) {
            HStack(spacing: theme.space.s10) {
                if isLimited {
                    SettingsButton(.tertiary, "Choose Skills…", size: .compact) {
                        query = ""
                        showingPicker = true
                    }
                    .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
                        picker
                    }
                }

                Toggle(
                    "",
                    isOn: Binding(
                        get: { isLimited },
                        set: { setLimited($0) }
                    )
                )
                .settingsSwitch()
                .accessibilityLabel(Text("Limit to selected skills", bundle: .module))
            }
        }
    }

    // MARK: - Chooser

    private struct SkillGroupRow: Identifiable {
        let entry: SkillScope.GroupEntry
        let title: String
        let members: [Skill]
        /// Members matching the search; all of them when the title matches.
        let shown: [Skill]
        var id: String { SkillScope.allowListKey(for: entry.entry) }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private func matches(_ skill: Skill) -> Bool {
        let q = trimmedQuery
        return q.isEmpty || skill.name.lowercased().contains(q) || skill.description.lowercased().contains(q)
    }

    private func sections() -> (groups: [SkillGroupRow], loose: [Skill]) {
        let (groups, loose) = SkillScope.grouped(installed)
        let q = trimmedQuery
        let shownGroups = groups.compactMap { group -> SkillGroupRow? in
            let title = Self.title(for: group.entry)
            let shown = q.isEmpty || title.lowercased().contains(q) ? group.skills : group.skills.filter(matches)
            guard !shown.isEmpty else { return nil }
            return SkillGroupRow(entry: group.entry, title: title, members: group.skills, shown: shown)
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return (shownGroups, loose.filter(matches))
    }

    @MainActor
    private static func title(for entry: SkillScope.GroupEntry) -> String {
        switch entry {
        case .pack(let id):
            return MCPProvider.packName(for: id) ?? PluginDisplayNameResolver.displayName(for: id)
        case .collection(let repo):
            return SkillCatalogService.shared.collections.first { $0.id == repo.lowercased() }?.title ?? repo
        }
    }

    private var picker: some View {
        let (groups, loose) = sections()
        let missing = trimmedQuery.isEmpty ? agent?.missingAllowListedSkills(in: installed) ?? [] : []
        return VStack(alignment: .leading, spacing: theme.space.s0) {
            Text("Skills this agent can use", bundle: .module)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.primary)
                .padding([.horizontal, .top], theme.space.s12)
            SearchField(text: $query, placeholder: "Search skills", fillsAvailableWidth: true, autofocus: true)
                .padding(theme.space.s8)
            Divider()
            if groups.isEmpty && loose.isEmpty && missing.isEmpty {
                Text("No matches", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, theme.space.s24)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        ForEach(groups) { group in groupRows(group) }
                        ForEach(loose) { skill in skillRow(skill) }
                        ForEach(missing, id: \.self) { name in missingRow(name) }
                    }
                    .padding(.vertical, theme.space.s6)
                }
                .frame(maxHeight: 360)
            }
        }
        .frame(width: SettingsSheetWidth.compact)
        .background(theme.surface.overlay)
    }

    @ViewBuilder
    private func groupRows(_ group: SkillGroupRow) -> some View {
        let isOpen = !trimmedQuery.isEmpty || expanded.contains(group.id)
        HStack(spacing: theme.space.s6) {
            Toggle(sources: groupSources(group), isOn: \.self) {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(group.title)
                        .font(SettingsFont.body)
                        .foregroundColor(theme.text.primary)
                    Text(group.members.count == 1 ? L("1 skill") : L("\(group.members.count) skills"))
                        .textStyle(.footnote)
                        .foregroundColor(theme.text.tertiary)
                }
            }
            .settingsCheckbox()
            Spacer(minLength: theme.space.s4)
            SettingsIconButton(
                isOpen ? "chevron.down" : "chevron.right",
                help: isOpen ? "Hide skills" : "Show skills",
                size: .compact
            ) {
                if expanded.contains(group.id) { expanded.remove(group.id) } else { expanded.insert(group.id) }
            }
            .disabled(!trimmedQuery.isEmpty)
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s4)
        if isOpen {
            ForEach(group.shown) { skill in
                skillRow(skill).padding(.leading, theme.space.s24)
            }
        }
    }

    /// Two sources so the checkbox reads on, mixed or off from the group's
    /// state; either one writes the whole group.
    private func groupSources(_ group: SkillGroupRow) -> [Binding<Bool>] {
        let tick = SkillScope.tick(for: group.entry, members: group.members, in: agent?.skillNames ?? [])
        let write: (Bool) -> Void = { setGroup(group, allowed: $0) }
        return [
            Binding(get: { tick != .off }, set: write),
            Binding(get: { tick == .on }, set: write),
        ]
    }

    private func skillRow(_ skill: Skill) -> some View {
        Toggle(
            isOn: Binding(
                get: { agent?.allowsSkill(skill) ?? false },
                set: { setSkill(skill, allowed: $0) }
            )
        ) {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(skill.name)
                    .font(SettingsFont.body)
                    .foregroundColor(theme.text.primary)
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .textStyle(.footnote)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .settingsCheckbox()
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s4)
    }

    private func missingRow(_ name: String) -> some View {
        HStack(spacing: theme.space.s6) {
            Image(systemName: "exclamationmark.triangle")
                .glyphSize(.micro)
                .foregroundColor(theme.status.warning.foreground)
            Text("\(name) — not installed", bundle: .module)
                .font(SettingsFont.body)
                .foregroundColor(theme.text.secondary)
            Spacer()
            SettingsIconButton("xmark", help: "Remove from the list", size: .compact) {
                removeEntry(name)
            }
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s4)
    }

    // MARK: - Writes

    /// Turning the limit on starts from every installed skill, so nothing
    /// changes until the user unticks some.
    private func setLimited(_ limited: Bool) {
        guard var agent else { return }
        agent.skillNames = limited ? SkillScope.everyInstalledEntry(installed) : nil
        agentManager.update(agent)
    }

    private func setGroup(_ group: SkillGroupRow, allowed: Bool) {
        guard var agent, let names = agent.skillNames else { return }
        let updated = SkillScope.setGroup(
            group.entry, members: group.members, allowed: allowed, in: names, installed: installed)
        guard updated != names else { return }
        agent.skillNames = updated
        agentManager.update(agent)
    }

    private func setSkill(_ skill: Skill, allowed: Bool) {
        guard var agent, let names = agent.skillNames else { return }
        agent.skillNames = SkillScope.setSkill(skill, allowed: allowed, in: names, installed: installed)
        agentManager.update(agent)
    }

    private func removeEntry(_ entry: String) {
        guard var agent, var names = agent.skillNames else { return }
        names.removeAll { $0 == entry }
        agent.skillNames = names
        agentManager.update(agent)
    }
}
