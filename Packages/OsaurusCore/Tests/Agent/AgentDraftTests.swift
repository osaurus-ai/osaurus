//
//  AgentDraftTests.swift
//  OsaurusCoreTests
//
//  The New Agent draft: the store's Configurator patches (same mapping as
//  `osaurus_config`, all-or-nothing, hand edits kept), panel edits and the
//  notes they leave for the Configurator, and the `agent_draft` tool's
//  gate, patch, and tools lookup. Nothing here may add an agent.
//

import Foundation
import Testing

@testable import OsaurusCore

private func entry(_ json: String) throws -> AgentEntry {
    try JSONDecoder().decode(AgentEntry.self, from: Data(json.utf8))
}

private func result(_ envelope: String) -> [String: Any]? {
    guard let object = (try? JSONSerialization.jsonObject(with: Data(envelope.utf8))) as? [String: Any] else {
        return nil
    }
    return object
}

@Suite(.serialized)
@MainActor
struct AgentDraftStoreTests {

    private func freshDraft() -> AgentDraft {
        ConfigurationDomainBootstrap.registerBuiltIns()
        return AgentDraftStore.shared.create(sessionID: UUID().uuidString)
    }

    @Test
    func newDraft_isEmptyAutoModeAndNotAnAgent() {
        let before = AgentManager.shared.agents.count
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        #expect(draft.isEmpty)
        #expect(!draft.isCreated)
        #expect(draft.agent.toolSelectionMode == .auto)
        #expect(AgentManager.shared.agents.count == before)
        #expect(AgentManager.shared.agent(for: draft.agent.id) == nil)
    }

    @Test
    func newDraft_seedsARandomMascot() {
        let drafts = (0..<24).map { _ in freshDraft() }
        defer { for d in drafts { AgentDraftStore.shared.delete(d.id) } }
        let avatars = drafts.compactMap(\.agent.avatar)
        #expect(avatars.count == drafts.count)
        let allMascots = avatars.allSatisfy { AgentMascot(rawValue: $0) != nil }
        let allEmpty = drafts.allSatisfy(\.isEmpty)
        #expect(allMascots)
        #expect(Set(avatars).count > 1, "24 drafts all got \(avatars.first ?? "nil")")
        #expect(allEmpty, "a seeded avatar doesn't start the draft")
    }

    @Test
    func unfinishedDrafts_skipEmptyAndCreatedNewestFirst() throws {
        let empty = freshDraft()
        let older = freshDraft()
        let newer = freshDraft()
        let created = freshDraft()
        defer { for d in [empty, older, newer, created] { AgentDraftStore.shared.delete(d.id) } }
        AgentDraftStore.shared.applyUserEdit(older.id, .name) { $0.name = "Older" }
        AgentDraftStore.shared.applyUserEdit(newer.id, .name) { $0.name = "Newer" }
        AgentDraftStore.shared.applyUserEdit(created.id, .name) { $0.name = "Made" }
        AgentDraftStore.shared.markCreated(created.id, agentId: UUID())

        let ours: Set<UUID> = [empty.id, older.id, newer.id, created.id]
        let unfinished = AgentDraftStore.shared.unfinishedDrafts.filter { ours.contains($0.id) }
        #expect(unfinished.map(\.agent.name) == ["Newer", "Older"])
    }

    @Test
    func patch_mapsLikeConfigApplyAndKeepsTheAvatar() throws {
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        let patch = try entry(
            #"{"name": "Trip Planner", "description": "Plans trips.", "avatar": "green", "model": null,"#
                + #" "system_prompt": "You plan trips.", "capabilities": {"web_search_enabled": true}}"#)
        let outcome = try AgentDraftStore.shared.applyConfiguratorPatch(
            draft.id, entry: patch, reasons: ["web_search_enabled": "Looks up flights."])
        #expect(Set(outcome.changed) == [.name, .description, .avatar, .model, .instructions, .tools])

        let patched = try #require(AgentDraftStore.shared.draft(id: draft.id))
        var expected = draft.agent
        _ = try ConfigApplier.patchDraft(&expected, with: patch)
        #expect(patched.agent.name == expected.name)
        #expect(patched.agent.systemPrompt == expected.systemPrompt)
        #expect(patched.agent.avatar == "green")
        #expect(AgentDraftTool.enabledCapabilities(patched.agent).contains("web_search_enabled"))
        #expect(patched.reasons["web_search_enabled"] == "Looks up flights.")
        #expect(ConfigExporter.exportAgent(patched.agent).avatar == "green")
        #expect(AgentManager.shared.agent(for: draft.agent.id) == nil, "a patch must never save an agent")
    }

    @Test
    func patch_isAllOrNothing() throws {
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        #expect(throws: AgentDraftStore.PatchError.self) {
            try AgentDraftStore.shared.applyConfiguratorPatch(
                draft.id, entry: try entry(#"{"name": "Bad", "avatar": "not-a-mascot"}"#))
        }
        #expect(AgentDraftStore.shared.draft(id: draft.id)?.agent.name == "")
        #expect(throws: AgentDraftStore.PatchError.self) {
            try AgentDraftStore.shared.applyConfiguratorPatch(
                draft.id,
                entry: try entry(#"{"name": "Bad", "tools": {"mode": "manual", "enabled": ["no_such_tool_xyz"]}}"#))
        }
        let after = try #require(AgentDraftStore.shared.draft(id: draft.id))
        #expect(after.agent.name == "")
        #expect(after.agent.toolSelectionMode == .auto)
    }

    @Test
    func handEdits_winUntilOverriddenAndReachTheNextTurn() throws {
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        let store = AgentDraftStore.shared
        store.applyUserEdit(draft.id, .name) { $0.name = "Mine" }
        #expect(store.draft(id: draft.id)?.userEdited == [.name])

        let kept = try store.applyConfiguratorPatch(
            draft.id, entry: try entry(#"{"name": "Theirs", "description": "Does things."}"#))
        #expect(kept.keptUserEdits == [.name])
        #expect(kept.changed == [.description])
        #expect(store.draft(id: draft.id)?.agent.name == "Mine")

        let context = try #require(store.takeTurnContext(sessionID: draft.sessionID))
        #expect(context.contains("\"Mine\""))
        #expect(store.takeTurnContext(sessionID: draft.sessionID) == nil, "notes are delivered once")

        _ = try store.applyConfiguratorPatch(
            draft.id, entry: try entry(#"{"name": "Theirs"}"#), overrideUserEdits: true)
        #expect(store.draft(id: draft.id)?.agent.name == "Theirs")
        #expect(store.draft(id: draft.id)?.userEdited.isEmpty == true)
    }

    @Test
    func panelSettings_leaveNoNoteAndCreatedDraftsAreFrozen() throws {
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        let store = AgentDraftStore.shared
        let overrides = AgentGenerationSettings(topK: 24, speculativeDecoding: false)
        store.applyPanelSetting(draft.id) {
            $0.settings.showResponseMetrics = true
            $0.temperature = 0.6
            $0.generationSettings = overrides
        }
        #expect(store.draft(id: draft.id)?.agent.settings.showResponseMetrics == true)
        #expect(store.draft(id: draft.id)?.agent.temperature == 0.6)
        #expect(store.draft(id: draft.id)?.agent.generationSettings == overrides)
        #expect(store.draft(id: draft.id)?.userEdited.isEmpty == true)
        #expect(store.takeTurnContext(sessionID: draft.sessionID) == nil)

        store.markCreated(draft.id, agentId: draft.agent.id)
        #expect(throws: AgentDraftStore.PatchError.self) {
            try store.applyConfiguratorPatch(draft.id, entry: try entry(#"{"name": "Later"}"#))
        }
        store.applyUserEdit(draft.id, .name) { $0.name = "Later" }
        store.applyPanelSetting(draft.id) { $0.generationSettings = nil }
        #expect(store.draft(id: draft.id)?.agent.name == "")
        #expect(store.draft(id: draft.id)?.agent.generationSettings == overrides)
    }

    @Test
    func drafts_surviveAReload() throws {
        let draft = freshDraft()
        defer { AgentDraftStore.shared.delete(draft.id) }
        _ = try AgentDraftStore.shared.applyConfiguratorPatch(
            draft.id, entry: try entry(#"{"name": "Persisted", "avatar": "orange"}"#))
        AgentDraftStore.shared.reload()
        let loaded = try #require(AgentDraftStore.shared.draft(forSession: draft.sessionID))
        #expect(loaded.agent.name == "Persisted")
        #expect(loaded.agent.avatar == "orange")
        #expect(loaded.touched.contains(.avatar))
    }
}

@Suite(.serialized)
@MainActor
struct AgentDraftToolTests {

    private func run(_ args: String, agentId: UUID = Agent.configuratorId, session: String?) async throws -> [String: Any] {
        let raw = try await ChatExecutionContext.$currentAgentId.withValue(agentId) {
            try await ChatExecutionContext.$currentSessionId.withValue(session) {
                try await AgentDraftTool().execute(argumentsJSON: args)
            }
        }
        return try #require(result(raw), "not JSON: \(raw)")
    }

    @Test
    func onlyTheConfiguratorInADraftChatCanUseIt() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let draft = AgentDraftStore.shared.create(sessionID: UUID().uuidString)
        defer { AgentDraftStore.shared.delete(draft.id) }
        let other = try await run(#"{"action": "get"}"#, agentId: Agent.defaultId, session: draft.sessionID)
        #expect(other["ok"] as? Bool == false)
        let noDraft = try await run(#"{"action": "get"}"#, session: UUID().uuidString)
        #expect(noDraft["ok"] as? Bool == false)
        let ok = try await run(#"{"action": "get"}"#, session: draft.sessionID)
        #expect(ok["ok"] as? Bool == true)
    }

    @Test
    func patch_returnsTheDraftAndRejectsUnknownKeys() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let draft = AgentDraftStore.shared.create(sessionID: UUID().uuidString)
        defer { AgentDraftStore.shared.delete(draft.id) }
        let empty = try await run(#"{"action": "patch", "why": "x"}"#, session: draft.sessionID)
        #expect(empty["ok"] as? Bool == false)

        let good = try await run(
            #"{"action": "patch", "name": "Scout", "avatar": "blue", "why": "Fits a lookout."}"#,
            session: draft.sessionID)
        #expect(good["ok"] as? Bool == true)
        let body = try #require(good["result"] as? [String: Any])
        #expect(Set(body["changed"] as? [String] ?? []) == ["name", "avatar"])
        let summary = try #require(body["draft"] as? [String: Any])
        #expect(summary["name"] as? String == "Scout")
        #expect(summary["created"] as? Bool == false)
        #expect(AgentDraftStore.shared.draft(id: draft.id)?.reasons["avatar"] == "Fits a lookout.")
        #expect(AgentManager.shared.agent(for: draft.agent.id) == nil)
    }

    /// The fields sit beside `action`, the shape `get` returns; an unknown
    /// field is rejected before anything runs, and `avatar: ""` (the
    /// name's initial) is a real value, not an omitted one.
    @Test
    func patch_preflightTakesTopLevelFieldsAndKeepsAnEmptyAvatar() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let tool = AgentDraftTool()
        #expect(tool.bypassRegistryTimeout, "import's reader keeps its own deadline, as `osaurus_import` does")
        func preflight(_ args: String) -> ToolRegistry.PreflightOutcome {
            ToolRegistry.preflight(
                argumentsJSON: args, schema: tool.parameters, toolName: tool.name,
                preservingEmpty: tool.preservedEmptyStringArguments)
        }
        guard case .rejected = preflight(#"{"action": "patch", "persona": "x"}"#) else {
            Issue.record("an unknown patch field passed preflight")
            return
        }
        guard case .rejected = preflight(#"{"action": "patch", "agent": {"name": "Scout"}}"#) else {
            Issue.record("a nested `agent` object passed preflight")
            return
        }

        let draft = AgentDraftStore.shared.create(sessionID: UUID().uuidString)
        defer { AgentDraftStore.shared.delete(draft.id) }
        _ = try await run(#"{"action": "patch", "name": "Scout", "avatar": "blue"}"#, session: draft.sessionID)
        guard case .ready(let args) = preflight(#"{"action": "patch", "avatar": "", "system_prompt": "You keep watch."}"#)
        else {
            Issue.record("preflight rejected a flat patch")
            return
        }
        let response = try await run(args, session: draft.sessionID)
        #expect(response["ok"] as? Bool == true, "\(response)")
        let updated = try #require(AgentDraftStore.shared.draft(id: draft.id))
        #expect(updated.agent.avatar == nil || updated.agent.avatar == "")
        #expect(updated.agent.name == "Scout")
        #expect(updated.agent.systemPrompt == "You keep watch.")
    }

    @Test
    func toolsLookup_returnsExactAssignableNames() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let draft = AgentDraftStore.shared.create(sessionID: UUID().uuidString)
        defer { AgentDraftStore.shared.delete(draft.id) }
        let response = try await run(#"{"action": "tools", "query": "web search"}"#, session: draft.sessionID)
        let body = try #require(response["result"] as? [String: Any])
        let capabilities = try #require(body["capabilities"] as? [[String: Any]])
        #expect(capabilities.contains { $0["key"] as? String == "web_search_enabled" })
        let assignable = Set(ToolRegistry.shared.listDynamicTools().map(\.name))
        for row in body["tools"] as? [[String: Any]] ?? [] {
            let name = try #require(row["name"] as? String)
            #expect(assignable.contains(name), "\(name) is not an assignable tool")
        }
    }

    @Test
    func toolsLookup_findsAbilitiesByTheJobAndSaysWhenNothingMatched() async throws {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let draft = AgentDraftStore.shared.create(sessionID: UUID().uuidString)
        defer { AgentDraftStore.shared.delete(draft.id) }
        let budget = try await run(
            #"{"action": "tools", "query": "budget spending transactions finance"}"#, session: draft.sessionID)
        let found = try #require(budget["result"] as? [String: Any])
        let keys = (found["capabilities"] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String }
        #expect(keys.contains("calculator_enabled"), "\(keys)")
        #expect(found["capabilities_note"] == nil)

        let wordForm = try await run(#"{"action": "tools", "query": "budgeting"}"#, session: draft.sessionID)
        let formKeys = ((wordForm["result"] as? [String: Any])?["capabilities"] as? [[String: Any]] ?? [])
            .compactMap { $0["key"] as? String }
        #expect(formKeys.contains("calculator_enabled"), "\(formKeys)")
        #expect(AgentDraftTool.stem("notes") == "note")
        #expect(AgentDraftTool.stem("news") == "news")

        let none = try await run(#"{"action": "tools", "query": "zqxv"}"#, session: draft.sessionID)
        let empty = try #require(none["result"] as? [String: Any])
        #expect((empty["capabilities"] as? [[String: Any]])?.isEmpty == true)
        #expect(empty["capabilities_note"] is String)
    }
}
