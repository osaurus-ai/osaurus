//
//  SkillAllowList.swift
//  osaurus
//
//  An agent's skill allow-list (`Agent.skillNames`) names skills the way
//  people and documents do: by display name, by Agent Skills slug, by exact
//  qualified name, or by group — every skill of a pack (`pack:<plugin id>`)
//  or of a GitHub collection (`collection:owner/repo`). One matcher serves
//  the prompt manifest, `capabilities` search and load, slash commands, the
//  editor and setup checks, so they cannot disagree about a skill.
//

import Foundation

extension Skill {
    /// Whether an allow-list entry names this skill: the display name
    /// (case-insensitive), the slug of the name or of the on-disk folder,
    /// the exact qualified name, or a pack or collection containing it.
    public func matchesAllowListEntry(_ entry: String) -> Bool {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if name.caseInsensitiveCompare(trimmed) == .orderedSame { return true }
        if let group = SkillScope.GroupEntry(trimmed) { return group.contains(self) }
        if trimmed.contains("/") { return qualifiedName.caseInsensitiveCompare(trimmed) == .orderedSame }
        let slug = Skill.agentSkillsSlug(for: trimmed)
        guard !slug.isEmpty else { return false }
        return Skill.agentSkillsSlug(for: name) == slug || directoryName?.lowercased() == slug
    }

    /// Exact address that stays unique when display names collide:
    /// `<origin>/<folder>`. The folder is unique on disk (built-ins are
    /// separated by their `builtin` origin); the origin keeps it readable —
    /// `user/pdf`, `document-skills/pdf-2`, `builtin/web-researcher`.
    public var qualifiedName: String {
        "\(originKey)/\(directoryName ?? xplaceholder_agentSkillsNamex)"
    }

    /// Short, slug-form name of where the skill came from.
    var originKey: String {
        if isBuiltIn { return "builtin" }
        if let pluginId, let last = pluginId.split(separator: "/").last {
            let slug = Skill.agentSkillsSlug(for: String(last))
            if !slug.isEmpty { return slug }
        }
        if let source {
            let slug = Skill.agentSkillsSlug(for: source.owner)
            if !slug.isEmpty { return slug }
        }
        return "user"
    }

    /// `owner/repo` this skill was added from: its recorded source, or the
    /// repository in a GitHub plugin id (`github:owner/repo/plugin`).
    public var originRepo: String? {
        if let source { return source.repo }
        guard let pluginId, pluginId.lowercased().hasPrefix("github:") else { return nil }
        let parts = pluginId.dropFirst("github:".count).split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])"
    }
}

extension Agent {
    /// The Skills ability is on: the prompt lists the agent's skills and it
    /// may add skills from the catalog. Off, its skills are still found and
    /// loaded on demand. The Default agent never has it.
    public var skillsOn: Bool { id != Agent.defaultId && settings.skillsEnabled }

    /// Whether this agent may see and load `skill`. No list means every skill.
    public func allowsSkill(_ skill: Skill) -> Bool {
        guard let skillNames else { return true }
        return skillNames.contains { skill.matchesAllowListEntry($0) }
    }

    /// Allow-list entries that name no skill in `skills`.
    public func missingAllowListedSkills(in skills: [Skill]) -> [String] {
        guard let skillNames else { return [] }
        return skillNames.filter { entry in !skills.contains { $0.matchesAllowListEntry(entry) } }
    }
}

/// The skills an agent can use, and the names the model sees for them.
public enum SkillScope {
    /// An allow-list entry that names a group of skills.
    public enum GroupEntry: Equatable {
        /// Every skill installed by a pack (Claude plugin), by plugin id.
        case pack(String)
        /// Every skill added from a GitHub repository, `owner/repo`.
        case collection(String)

        static let packPrefix = "pack:"
        static let collectionPrefix = "collection:"

        public init?(_ entry: String) {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            func value(after prefix: String) -> String? {
                let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
            if lower.hasPrefix(Self.packPrefix), let id = value(after: Self.packPrefix) {
                self = .pack(id)
            } else if lower.hasPrefix(Self.collectionPrefix), let repo = value(after: Self.collectionPrefix) {
                self = .collection(repo)
            } else {
                return nil
            }
        }

        public var entry: String {
            switch self {
            case .pack(let id): return Self.packPrefix + id
            case .collection(let repo): return Self.collectionPrefix + repo
            }
        }

        public func contains(_ skill: Skill) -> Bool {
            switch self {
            case .pack(let id):
                return skill.pluginId?.caseInsensitiveCompare(id) == .orderedSame
            case .collection(let repo):
                return skill.originRepo?.caseInsensitiveCompare(repo) == .orderedSame
            }
        }
    }

    /// Key that identifies an allow-list entry for de-duplication and diffs:
    /// group and qualified entries verbatim (case-folded), plain names by
    /// slug, matching how `matchesAllowListEntry` reads them.
    public static func allowListKey(for entry: String) -> String {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if GroupEntry(trimmed) != nil || trimmed.contains("/") { return trimmed.lowercased() }
        return Skill.agentSkillsSlug(for: trimmed)
    }

    /// Whether `agentId` has the Skills ability. No agent context (a direct
    /// call) is unrestricted.
    @MainActor
    public static func skillsEnabled(for agentId: UUID?) -> Bool {
        guard let agentId else { return true }
        return AgentManager.shared.agent(for: agentId)?.skillsOn ?? false
    }

    /// Ids of the skills `agentId` may use, or nil when nothing restricts it
    /// (no agent context, or no list).
    @MainActor
    public static func allowedSkillIds(for agentId: UUID?) -> Set<UUID>? {
        guard let agentId, let agent = AgentManager.shared.agent(for: agentId), agent.skillNames != nil else {
            return nil
        }
        return Set(SkillManager.shared.skills.filter { agent.allowsSkill($0) }.map(\.id))
    }

    /// The name the model uses for each skill in `skills`: the display name,
    /// or `qualifiedName` when two of them share a display name, so every
    /// advertised `skill/<name>` loads exactly the skill it describes.
    public static func capabilityNames(for skills: [Skill]) -> [UUID: String] {
        var countByName: [String: Int] = [:]
        for skill in skills { countByName[skill.name.lowercased(), default: 0] += 1 }
        var names: [UUID: String] = [:]
        for skill in skills {
            names[skill.id] = (countByName[skill.name.lowercased()] ?? 0) > 1 ? skill.qualifiedName : skill.name
        }
        return names
    }

    // MARK: - Chooser

    /// The group the agent skill chooser shows `skill` under: its pack, or
    /// the GitHub collection it was added from. Nil for skills a person
    /// wrote and built-ins.
    public static func group(of skill: Skill) -> GroupEntry? {
        if let pluginId = skill.pluginId { return .pack(pluginId) }
        if skill.source != nil, let repo = skill.originRepo { return .collection(repo) }
        return nil
    }

    /// `skills` split into groups (in first-seen order) and skills in none.
    public static func grouped(_ skills: [Skill]) -> (groups: [(entry: GroupEntry, skills: [Skill])], loose: [Skill]) {
        var groups: [(entry: GroupEntry, skills: [Skill])] = []
        var loose: [Skill] = []
        for skill in skills {
            guard let entry = group(of: skill) else {
                loose.append(skill)
                continue
            }
            let key = allowListKey(for: entry.entry)
            if let index = groups.firstIndex(where: { allowListKey(for: $0.entry.entry) == key }) {
                groups[index].skills.append(skill)
            } else {
                groups.append((entry, [skill]))
            }
        }
        return (groups, loose)
    }

    public enum Tick: Equatable { case on, mixed, off }

    /// A group is on when its entry is listed or every member is allowed.
    public static func tick(for group: GroupEntry, members: [Skill], in names: [String]) -> Tick {
        let key = allowListKey(for: group.entry)
        if names.contains(where: { allowListKey(for: $0) == key }) { return .on }
        let allowed = members.filter { skill in names.contains { skill.matchesAllowListEntry($0) } }.count
        if allowed == 0 { return .off }
        return allowed == members.count ? .on : .mixed
    }

    /// The entry naming exactly `skill`: its display name, or its qualified
    /// name when another installed skill shares the display name.
    public static func entry(for skill: Skill, installed: [Skill]) -> String {
        let shared = installed.contains {
            $0.id != skill.id && $0.name.caseInsensitiveCompare(skill.name) == .orderedSame
        }
        return shared ? skill.qualifiedName : skill.name
    }

    /// Tick or untick a whole group. Ticking lists the group itself, so
    /// skills added to it later are included; entries it now covers go.
    public static func setGroup(
        _ group: GroupEntry,
        members: [Skill],
        allowed: Bool,
        in names: [String],
        installed: [Skill]
    ) -> [String] {
        let key = allowListKey(for: group.entry)
        var result = names.filter { entry in
            if allowListKey(for: entry) == key { return false }
            return !namesOnly(members, entry: entry, installed: installed)
        }
        if allowed { result.append(group.entry) }
        return result
    }

    /// Tick or untick one skill. Unticking a skill a group entry covers
    /// replaces that entry with the group's other members.
    public static func setSkill(_ skill: Skill, allowed: Bool, in names: [String], installed: [Skill]) -> [String] {
        if allowed {
            guard !names.contains(where: { skill.matchesAllowListEntry($0) }) else { return names }
            return names + [entry(for: skill, installed: installed)]
        }
        var result: [String] = []
        for name in names where skill.matchesAllowListEntry(name) {
            guard let group = GroupEntry(name) else { continue }
            for other in installed where other.id != skill.id && group.contains(other) {
                let otherEntry = entry(for: other, installed: installed)
                if !result.contains(otherEntry) { result.append(otherEntry) }
            }
        }
        let kept = names.filter { !skill.matchesAllowListEntry($0) }
        return kept + result.filter { candidate in !kept.contains { allowListKey(for: $0) == allowListKey(for: candidate) } }
    }

    /// Entries that name every installed skill: one per group, plus each
    /// skill in none.
    public static func everyInstalledEntry(_ installed: [Skill]) -> [String] {
        let (groups, loose) = grouped(installed)
        return groups.map(\.entry.entry) + loose.map { entry(for: $0, installed: installed) }
    }

    /// Whether `entry` is a plain entry that names only skills in `members`.
    private static func namesOnly(_ members: [Skill], entry: String, installed: [Skill]) -> Bool {
        guard GroupEntry(entry) == nil else { return false }
        let named = installed.filter { $0.matchesAllowListEntry(entry) }
        let memberIds = Set(members.map(\.id))
        return !named.isEmpty && named.allSatisfy { memberIds.contains($0.id) }
    }
}
