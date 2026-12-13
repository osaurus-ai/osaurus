//
//  SkillAddTool.swift
//  OsaurusCore — Skills
//
//  `add_skill`: add a catalog skill an agent found through `capabilities`
//  search, after the person approves, and return it loaded so the agent can
//  use it in the same turn. Loaded on demand like `update_skill`; asks every
//  time; never offered to background, scheduled, or delegated runs.
//

import Foundation

final class SkillAddTool: OsaurusTool, PermissionedTool, PerCallApprovalTool, ApprovalFactsTool,
    @unchecked Sendable
{
    static let toolName = "add_skill"
    let name = SkillAddTool.toolName

    let description =
        "Add a skill from the Osaurus catalog that a `capabilities` search marked \"not installed\", "
        + "then get its instructions in the result. The user approves every add; if they decline, "
        + "continue without it and do not ask again for the same skill. Use only an id from those "
        + "search results."

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy { .ask }

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "skill": .object([
                "type": .string("string"),
                "description": .string("The catalog id from a \"not installed\" search result."),
            ]),
            "reason": .object([
                "type": .string("string"),
                "description": .string("One line on how this skill helps with the user's request."),
            ]),
        ]),
        "required": .array([.string("skill")]),
    ])

    init() {}

    /// Whether this run may see catalog suggestions and `add_skill`: a person
    /// is present, the switch is on, and the agent is not the Orchestrator or
    /// a hidden built-in.
    @MainActor
    static func suggestionsAllowed(agentId: UUID?) -> Bool {
        guard SkillCatalogService.shared.agentSuggestionsEnabled, let agentId,
            agentId != Agent.defaultId, !Agent.isHiddenBuiltIn(agentId),
            SkillScope.skillsEnabled(for: agentId)
        else { return false }
        return ChatExecutionContext.hasPersonPresent
    }

    /// The catalog skill `id` names, from the on-device index cache.
    @MainActor
    static func catalogSkill(id: String) -> SkillCatalogEntry? {
        let catalog = SkillCatalogService.shared
        catalog.loadCachedIndexes()
        guard let entry = catalog.entry(id: id), entry.kind == .skill else { return nil }
        return entry
    }

    func approvalFacts(argumentsJSON: String) async -> String? {
        guard let id = Self.skillId(from: argumentsJSON) else { return nil }
        return await MainActor.run { () -> String? in
            guard let entry = Self.catalogSkill(id: id) else { return nil }
            var facts: [String: Any] = [
                "skill": entry.name,
                "publisher": entry.publisher,
                "description": entry.summary,
                "details": entry.githubURL?.absoluteString ?? entry.repo,
            ]
            if entry.runsCode { facts["runs_code"] = "Yes, inside the agent's sandbox" }
            if let reason = Self.reason(from: argumentsJSON) { facts["reason"] = reason }
            guard let data = try? JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys]) else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }
        let idReq = requireString(args, "skill", expected: "catalog skill id", tool: name)
        guard case .value(let rawId) = idReq else { return idReq.failureEnvelope ?? "" }
        let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        let agentId = ChatExecutionContext.currentAgentId

        enum Lookup { case found(SkillCatalogEntry), unavailable, missing }
        let lookup: Lookup = await MainActor.run {
            guard Self.suggestionsAllowed(agentId: agentId) else { return .unavailable }
            guard let entry = Self.catalogSkill(id: id) else { return .missing }
            return .found(entry)
        }
        let entry: SkillCatalogEntry
        switch lookup {
        case .found(let found):
            entry = found
        case .unavailable:
            return ToolEnvelope.failure(
                kind: .rejected,
                message: "Adding skills is not available in this conversation. Continue without it.",
                tool: name,
                retryable: false
            )
        case .missing:
            return ToolEnvelope.failure(
                kind: .notFound,
                message: "No catalog skill '\(id)'. Use an id from a \"not installed\" search result.",
                field: "skill",
                tool: name,
                retryable: false
            )
        }

        let skill: Skill
        do {
            let existing = await MainActor.run { SkillCatalogService.shared.installedSkill(for: entry) }
            if let existing {
                skill = existing
            } else {
                guard let added = try await SkillCatalogService.shared.add(entry).first else {
                    throw SkillCatalogError.nothingToAdd(entry.name)
                }
                skill = added
            }
        } catch {
            return ToolEnvelope.failure(
                kind: .executionError,
                message: "Could not add '\(entry.name)': \(error.localizedDescription)",
                tool: name,
                retryable: true
            )
        }

        let idName: String = await MainActor.run {
            Self.allowOnAgent(skill, agentId: agentId)
            SkillUsageStore.shared.record(skillId: skill.id, agentId: agentId)
            return SkillManager.shared.skills(named: skill.name).count > 1 ? skill.qualifiedName : skill.name
        }
        let body = await SkillManager.shared.buildFullInstructions(
            for: skill,
            fileIds: .init(skillName: idName, loader: "capabilities")
        )
        return ToolEnvelope.success(
            tool: name,
            text: "Added skill \"\(skill.name)\" from \(entry.publisher). It is installed as "
                + "`skill/\(idName)` and loaded below; follow it now.\n\n## Skill: \(skill.name)\n\(body)"
        )
    }

    /// An agent limited to selected skills gets the new one on its list, so
    /// the add is usable now and in later chats.
    @MainActor
    static func allowOnAgent(_ skill: Skill, agentId: UUID?) {
        guard let agentId, var agent = AgentManager.shared.agent(for: agentId),
            let names = agent.skillNames, !agent.allowsSkill(skill)
        else { return }
        agent.skillNames = names + [skill.qualifiedName]
        AgentManager.shared.update(agent)
    }

    private static func arguments(_ json: String) -> [String: Any]? {
        json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func skillId(from json: String) -> String? {
        (arguments(json)?["skill"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func reason(from json: String) -> String? {
        guard let reason = (arguments(json)?["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !reason.isEmpty
        else { return nil }
        return reason
    }
}
