//
//  AgentModelLockTests.swift
//  OsaurusCoreTests
//
//  A model set in a custom agent's configuration is the only one its chats
//  run on. A model picked in a chat is remembered apart (`lastUsedModel`) and
//  never locks. Records from before that rule, where a pick overwrote the
//  configured model, are told apart by the old Lock Model switch.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct AgentModelLockTests {

    private func lockedAgent(model: String? = "anthropic/sonnet-5") -> Agent {
        var agent = AgentManager.newCustomAgentRecord(name: "Locked Bot")
        agent.defaultModel = model
        return agent
    }

    // MARK: - Persistence

    /// An agent file as a build with the Lock Model switch left it.
    private func writeOldRecord(model: String, locked: Bool?) throws -> UUID {
        var agent = AgentManager.newCustomAgentRecord(name: "Old Record \(UUID().uuidString)")
        agent.defaultModel = model
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var json = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(agent)) as? [String: Any])
        json["modelLocked"] = locked
        json["lastUsedModel"] = nil
        let url = OsaurusPaths.agents().appendingPathComponent("\(agent.id.uuidString).json")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
        return agent.id
    }

    @Test
    func oldRecordWithTheSwitchOn_staysSetAndLocked() async throws {
        try await StoragePathsTestLock.shared.run { @MainActor in
            let id = try writeOldRecord(model: "foundation", locked: true)
            AgentManager.shared.refresh()
            #expect(AgentManager.shared.agent(for: id)?.defaultModel == "foundation")
            #expect(AgentManager.shared.lockedModel(for: id) == "foundation")
            _ = await AgentManager.shared.delete(id: id)
        }
    }

    @Test
    func oldRecordWithTheSwitchOff_keepsItsModelAndItsPicker() async throws {
        try await StoragePathsTestLock.shared.run { @MainActor in
            let id = try writeOldRecord(model: "mlx-test/last-pick", locked: nil)
            AgentManager.shared.refresh()
            let moved = try #require(AgentManager.shared.agent(for: id))
            #expect(moved.defaultModel == nil)
            #expect(moved.lastUsedModel == "mlx-test/last-pick")
            #expect(AgentManager.shared.lockedModel(for: id) == nil)
            #expect(
                AgentManager.shared.effectiveModel(for: id) == "mlx-test/last-pick", "it keeps running the same model")

            // Set on purpose now, the same model survives the next read from disk.
            AgentManager.shared.updateDefaultModel(for: id, model: "mlx-test/last-pick")
            let stored = try AgentStore.loadPersisted(id: id)
            #expect(stored.defaultModel == "mlx-test/last-pick")
            #expect(stored.modelLocked == true, "an older Osaurus reads the lock from this")
            _ = await AgentManager.shared.delete(id: id)
        }
    }

    @Test
    func duplicateCarriesTheModelAndTheLastPick() {
        #expect(AgentManager.lockedModel(of: AgentManager.duplicateRecord(from: lockedAgent(), name: "Copy")) != nil)
        var picked = AgentManager.newCustomAgentRecord(name: "Picked")
        picked.lastUsedModel = "mlx-test/picked"
        #expect(AgentManager.duplicateRecord(from: picked, name: "Copy").lastUsedModel == "mlx-test/picked")
    }

    // MARK: - lockedModel gating

    @Test
    func lockedModel_returnsTrimmedModelOnlyWhenEveryConditionHolds() {
        #expect(AgentManager.lockedModel(of: lockedAgent(model: "  anthropic/sonnet-5 \n")) == "anthropic/sonnet-5")

        var picked = lockedAgent(model: nil)
        picked.lastUsedModel = "anthropic/sonnet-5"
        #expect(AgentManager.lockedModel(of: picked) == nil, "a pick is not a setting")

        #expect(AgentManager.lockedModel(of: lockedAgent(model: nil)) == nil)
        #expect(AgentManager.lockedModel(of: lockedAgent(model: "   ")) == nil)

        var harness = lockedAgent()
        harness.runtime = .harness(UUID())
        #expect(AgentManager.lockedModel(of: harness) == nil)

        var builtInLoop = lockedAgent()
        builtInLoop.runtime = .builtIn
        #expect(AgentManager.lockedModel(of: builtInLoop) == "anthropic/sonnet-5")

        var orchestrator = Agent.default
        orchestrator.defaultModel = "anthropic/sonnet-5"
        #expect(AgentManager.lockedModel(of: orchestrator) == nil)
    }

    @Test
    func aPickNeverChangesASetModel_andClearingItGivesThePickerBack() async {
        let agent = AgentManager.newCustomAgentRecord(name: "Set Model \(UUID().uuidString)")
        AgentManager.shared.add(agent)

        AgentManager.shared.updateLastUsedModel(for: agent.id, model: "mlx-test/picked")
        #expect(AgentManager.shared.lockedModel(for: agent.id) == nil)
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "mlx-test/picked")

        AgentManager.shared.updateDefaultModel(for: agent.id, model: "foundation")
        #expect(AgentManager.shared.lockedModel(for: agent.id) == "foundation")
        AgentManager.shared.updateLastUsedModel(for: agent.id, model: "mlx-test/picked")
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "foundation")
        #expect(AgentManager.shared.agent(for: agent.id)?.lastUsedModel == nil)

        AgentManager.shared.updateDefaultModel(for: agent.id, model: nil)
        #expect(AgentManager.shared.lockedModel(for: agent.id) == nil)
        _ = await AgentManager.shared.delete(id: agent.id)
    }

    // MARK: - Over Sync

    private func setModel(
        _ agentId: UUID, _ model: String?, configure: Bool? = nil
    ) async -> SyncDeviceFeedContract.ManageResult {
        var request = SyncDeviceFeedContract.ManageRequest(
            id: UUID().uuidString, op: .setModel, agentId: agentId.uuidString, model: model, requestedMs: 0)
        request.configure = configure
        return await SyncManageFeed.perform(request)
    }

    /// Edit Agent sets the model; a chat's pick, or an older iPhone that
    /// can't say which it is, never sets a lock or changes one.
    @Test
    func aPhonesPickNeverLocks_andItsEditAgentDoes() async {
        let agent = AgentManager.newCustomAgentRecord(name: "Phone Model \(UUID().uuidString)")
        AgentManager.shared.add(agent)

        #expect(await setModel(agent.id, "mlx-test/picked").ok)
        #expect(AgentManager.shared.lockedModel(for: agent.id) == nil)
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "mlx-test/picked")

        #expect(await setModel(agent.id, "foundation", configure: true).ok)
        #expect(AgentManager.shared.lockedModel(for: agent.id) == "foundation")
        #expect(await setModel(agent.id, "mlx-test/picked").error == "agent_model_locked")
        #expect(await setModel(agent.id, nil).error == "agent_model_locked")
        #expect(AgentManager.shared.lockedModel(for: agent.id) == "foundation")

        #expect(await setModel(agent.id, "", configure: true).ok)
        #expect(AgentManager.shared.lockedModel(for: agent.id) == nil)
        _ = await AgentManager.shared.delete(id: agent.id)
    }

    @Test
    func thePhoneIsToldWhichAgentsHaveAModelSet() {
        let locked = lockedAgent()
        var picked = lockedAgent(model: nil)
        picked.lastUsedModel = "mlx-test/picked"
        let entries = SyncAgentDirectory.entries(agents: [locked, picked], hosting: true)
        #expect(entries.first { $0.id == locked.id.uuidString.lowercased() }?.modelLocked == true)
        #expect(entries.first { $0.id == picked.id.uuidString.lowercased() }?.modelLocked == nil)
    }

    /// A pick an iPhone kept from before the model was set neither runs nor
    /// declines the turn, whether the Mac still has it or not.
    @Test
    func aRunRequestsModelIsIgnoredForALockedAgent() throws {
        for asked in ["foundation", "mlx-test/uninstalled"] {
            let marker = HostRunRequest(device: "mac", requestedMs: 1, model: asked)
            let choices = try SyncHostRunner.choices(
                for: marker, requester: "mac", me: "mac", devices: [],
                pickerItems: [ModelPickerItem(id: "foundation", displayName: "Apple", source: .foundation)],
                lockedModel: "mlx-test/set"
            ).get()
            #expect(choices.run?.model == nil)
        }
    }

    // MARK: - Declarative document

    @Test
    func declarativeDocument_carriesModelLocked() throws {
        let yaml = """
            version: 1
            agents:
              - name: Locked Bot
                model: foundation
                model_locked: true
            """
        let document = try ConfigYAML.decode(yaml)
        #expect(document.agents?.first?.modelLocked == true)
        #expect(try ConfigYAML.encode(document).contains("model_locked: true"))

        let absent = try ConfigYAML.decode("version: 1\nagents:\n  - name: Plain\n")
        #expect(absent.agents?.first?.modelLocked == nil)
    }

    @Test
    func exporter_writesASetModelAndNeverAPick() {
        let set = ConfigExporter.exportAgent(lockedAgent())
        #expect(set.model.valueOrNil == "anthropic/sonnet-5")
        #expect(set.modelLocked == true)
        var picked = lockedAgent(model: nil)
        picked.lastUsedModel = "anthropic/sonnet-5"
        #expect(ConfigExporter.exportAgent(picked).model.valueOrNil == nil)
        #expect(ConfigExporter.exportAgent(picked).modelLocked == nil)
    }

    @Test
    func aDocumentsModelLocks_andModelLockedFalseOnlyEarnsANote() throws {
        var entry = AgentEntry(name: "Doc Bot")
        entry.model = .value("foundation")
        #expect(AgentManager.lockedModel(of: ConfigApplier.draftAgent(from: entry).agent) == "foundation")

        entry.modelLocked = false
        let refused = ConfigApplier.draftAgent(from: entry)
        #expect(AgentManager.lockedModel(of: refused.agent) == "foundation")
        #expect(refused.outcome.notes == [ConfigApplier.unlockedModelNote])

        // Applying a document that names no model leaves the last pick alone.
        var agent = lockedAgent(model: nil)
        agent.lastUsedModel = "mlx-test/picked"
        var untouched = AgentEntry(name: "Doc Bot")
        untouched.model = .null
        _ = try ConfigApplier.patchDraft(&agent, with: untouched)
        #expect(agent.lastUsedModel == "mlx-test/picked")
    }

    /// An agent created without a model starts on the current one, so it can
    /// run at once, and is not locked to a model nobody set.
    @Test
    func anAgentCreatedWithoutAModel_isNotLocked() async throws {
        let name = "No Model \(UUID().uuidString)"
        let document = try ConfigYAML.decode("version: 1\nagents:\n  - name: \(name)\n")
        _ = await ConfigApplier.apply(document: document, prune: false, caller: nil)
        let made = try #require(AgentManager.shared.agents.first { $0.name == name })
        #expect(made.defaultModel == nil)
        #expect(made.lastUsedModel == AgentManager.shared.orchestratorModelForNewAgents())
        #expect(AgentManager.shared.lockedModel(for: made.id) == nil)
        _ = await AgentManager.shared.delete(id: made.id)
    }

    // MARK: - Templates

    private func template(
        model: String? = "foundation", policy: TemplateRequirement.ModelPolicy?, locked: Bool? = nil
    ) -> AgentTemplate {
        var entry = AgentEntry(name: "T")
        if let model { entry.model = .value(model) }
        entry.modelLocked = locked
        var requirements = TemplateRequirements()
        if let model, let policy {
            requirements.models = [ModelRequirement(slot: ModelRequirement.agentSlot, preferred: model, strictness: policy)]
        }
        return AgentTemplate(name: "T", agent: entry, requirements: requirements)
    }

    @Test
    func alwaysMainModel_locksTheInstalledAgent() {
        #expect(template(policy: .always).resolvedEntry().modelLocked == true)
        #expect(template(policy: .preferred).resolvedEntry().modelLocked == nil)
        #expect(template(policy: nil).resolvedEntry().modelLocked == nil)
        #expect(template(model: nil, policy: .always).resolvedEntry().modelLocked == nil)
    }

    @Test
    func explicitOverrideOrEntryValue_winsOverStrictness() {
        var overrides = AgentEntry(name: "")
        overrides.modelLocked = false
        #expect(template(policy: .always).resolvedEntry(overrides: overrides).modelLocked == false)
        #expect(template(policy: .preferred, locked: true).resolvedEntry().modelLocked == true)
    }

    @Test
    func lockedEntry_derivesAnAlwaysRequirement() {
        var entry = AgentEntry(name: "T")
        entry.model = .value("foundation")
        entry.modelLocked = true
        let locked = AgentTemplate.agentRequirements(entry: entry, carried: TemplateRequirements())
        #expect(locked.models.first?.strictness == .always)

        entry.modelLocked = nil
        let unlocked = AgentTemplate.agentRequirements(entry: entry, carried: TemplateRequirements())
        #expect(unlocked.models.first?.strictness == .preferred)
    }
}
