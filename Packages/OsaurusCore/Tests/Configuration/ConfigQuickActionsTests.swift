//
//  ConfigQuickActionsTests.swift
//  OsaurusCoreTests
//
//  `agents[].quick_actions`: a chat apply only adds (4 per apply, 8 per
//  agent, duplicates skipped); every other caller sets the list exactly;
//  bundle imports leave it to the source-aware merge. Plan and apply agree.
//

import Foundation
import Testing

@testable import OsaurusCore

private func starters(_ count: Int, prefix: String = "Own") -> [AgentQuickAction] {
    (0..<count).map { AgentQuickAction(icon: "star", text: "\(prefix) \($0 + 1)", prompt: "\(prefix) prompt \($0 + 1).") }
}

private func entries(_ count: Int, prefix: String = "New") -> [AgentQuickActionEntry] {
    (0..<count).map { AgentQuickActionEntry(label: "\(prefix) \($0 + 1)", prompt: "\(prefix) prompt \($0 + 1).", icon: "star") }
}

@MainActor
private func agent(own: [AgentQuickAction]?, hidden: Bool? = nil) -> Agent {
    var agent = AgentManager.newCustomAgentRecord(name: "Probe")
    agent.chatQuickActions = own
    agent.chatQuickActionsHidden = hidden
    return agent
}

struct ConfigQuickActionsSchemaTests {
    @Test func theManifestAndYAMLKnowTheKey() throws {
        #expect(ConfigManifest.knownKeys["agents[]"]?.contains("quick_actions") == true)
        #expect(ConfigManifest.knownKeys["agents[].quick_actions[]"] == ["label", "prompt", "icon"])
        let decoded = try ConfigYAML.decode(
            """
            agents:
              - name: Trainer
                quick_actions:
                  - label: Plan My Meals
                    prompt: Plan my meals for the next 7 days.
                    icon: fork.knife
            """)
        #expect(
            decoded.agents?.first?.quickActions
                == [.init(label: "Plan My Meals", prompt: "Plan my meals for the next 7 days.", icon: "fork.knife")])
    }
}

@MainActor
struct ConfigQuickActionsResolveTests {
    @Test func chatAddsAtMostFourAndKeepsEveryExistingStarter() throws {
        let own = starters(2)
        let resolution = try #require(ConfigQuickActions.resolve(entries(6), for: agent(own: own), mode: .addOnly))
        #expect(resolution.changes)
        #expect(resolution.added.map(\.text) == ["New 1", "New 2", "New 3", "New 4"])
        #expect(Array(resolution.result?.prefix(2) ?? []) == own)
        #expect(resolution.result?.count == 6)
        #expect(resolution.notes.contains { $0.contains("New 5, New 6") && $0.contains("at most 4") })
    }

    @Test func chatStopsAtEightInTotal() throws {
        let resolution = try #require(ConfigQuickActions.resolve(entries(4), for: agent(own: starters(6)), mode: .addOnly))
        #expect(resolution.added.map(\.text) == ["New 1", "New 2"])
        #expect(resolution.result?.count == ConfigQuickActions.maxStarters)
        #expect(resolution.notes.contains { $0.contains("New 3, New 4") && $0.contains("at most 8") })
    }

    @Test func chatAddsNothingToAFullBarAndSaysSo() throws {
        let own = starters(8)
        let resolution = try #require(ConfigQuickActions.resolve(entries(4), for: agent(own: own), mode: .addOnly))
        #expect(!resolution.changes)
        #expect(resolution.result == own)
        #expect(resolution.notes.contains { $0.contains("Action Bar is full") })
    }

    @Test func chatSkipsDuplicatesOfExistingAndOfEachOther() throws {
        let own = starters(1)
        let incoming = [
            AgentQuickActionEntry(label: " own 1 ", prompt: "OWN PROMPT 1.", icon: "star"),
            AgentQuickActionEntry(label: "Fresh", prompt: "Fresh prompt.", icon: "star"),
            AgentQuickActionEntry(label: "fresh", prompt: "fresh prompt.", icon: "bolt"),
        ]
        let resolution = try #require(ConfigQuickActions.resolve(incoming, for: agent(own: own), mode: .addOnly))
        #expect(resolution.added.map(\.text) == ["Fresh"])
        #expect(resolution.notes.contains { $0.contains("already on the Action Bar") })
    }

    @Test func chatEmptyListChangesNothing() throws {
        let own = starters(3)
        let resolution = try #require(ConfigQuickActions.resolve([], for: agent(own: own), mode: .addOnly))
        #expect(!resolution.changes)
        #expect(resolution.result == own)
        #expect(resolution.notes.contains { $0.contains("General → Action Bar") })
    }

    @Test func chatOnTheDefaultsTakesTheStartersAsItsOwn() throws {
        let resolution = try #require(ConfigQuickActions.resolve(entries(4), for: agent(own: nil), mode: .addOnly))
        #expect(resolution.result?.map(\.text) == ["New 1", "New 2", "New 3", "New 4"])
        #expect(resolution.result?.allSatisfy { $0.source == nil } == true)
        let summary = ConfigQuickActions.summary(resolution, existing: nil, hidden: false)
        #expect(summary?.contains("replaces the default starters") == true)
    }

    @Test func exactSetsTheWholeListWithNoCap() throws {
        let own = starters(3)
        let incoming = [AgentQuickActionEntry(label: "Own 2", prompt: "Own prompt 2.", icon: "bolt")] + entries(11)
        let resolution = try #require(ConfigQuickActions.resolve(incoming, for: agent(own: own), mode: .exact))
        #expect(resolution.result?.count == 12)
        #expect(resolution.result?.first?.id == own[1].id, "a starter the agent has keeps its id")
        #expect(resolution.result?.first?.icon == "bolt")
        #expect(resolution.removed.map(\.text) == ["Own 1", "Own 3"])
        #expect(resolution.added.count == 11)
    }

    @Test func exactEmptyListRestoresTheDefaults() throws {
        let resolution = try #require(ConfigQuickActions.resolve([], for: agent(own: starters(2)), mode: .exact))
        #expect(resolution.changes)
        #expect(resolution.result == nil)
        var probe = agent(own: starters(2))
        ConfigQuickActions.apply(resolution, to: &probe)
        #expect(probe.chatQuickActions == nil)
        #expect(!probe.isActionBarHidden)
    }

    @Test func exactSameListIsNoChange() throws {
        let own = starters(3)
        let same = own.map { AgentQuickActionEntry(label: $0.text, prompt: $0.prompt, icon: $0.icon) }
        let resolution = try #require(ConfigQuickActions.resolve(same, for: agent(own: own), mode: .exact))
        #expect(!resolution.changes)
    }

    @Test func applyingKeepsAHiddenBarHidden() throws {
        var probe = agent(own: starters(2), hidden: true)
        let resolution = try #require(ConfigQuickActions.resolve(entries(1), for: probe, mode: .addOnly))
        ConfigQuickActions.apply(resolution, to: &probe)
        #expect(probe.isActionBarHidden)
        #expect(probe.chatQuickActions?.count == 3)
        #expect(ConfigQuickActions.summary(resolution, existing: starters(2), hidden: true)?.contains("stays hidden") == true)
    }

    @Test func bundleImportsLeaveTheListAlone() {
        #expect(ConfigQuickActions.resolve(entries(2), for: agent(own: starters(1)), mode: .keepExisting) == nil)
        #expect(ConfigApplyOptions.bundleImport.quickActions == .keepExisting)
        #expect(ConfigApplyOptions.chat.quickActions == .addOnly)
        #expect(ConfigApplyOptions.default.quickActions == .exact)
    }

    @Test func chatIconsOutsideTheCatalogBecomeSparkles() throws {
        let catalogIcon = try #require(SymbolCatalog.shared.all.first)
        #expect(ConfigQuickActions.resolveIcon(catalogIcon, keepsAnyDrawableIcon: false) == catalogIcon)
        #expect(ConfigQuickActions.resolveIcon("not.a.symbol.zzqx", keepsAnyDrawableIcon: false) == "sparkles")
        #expect(ConfigQuickActions.resolveIcon("", keepsAnyDrawableIcon: false) == "sparkles")
        #expect(ConfigQuickActions.resolveIcon("not.a.symbol.zzqx", keepsAnyDrawableIcon: true) == "sparkles")

        let (actions, notes) = ConfigQuickActions.resolved(
            [
                AgentQuickActionEntry(label: " ", prompt: "No label"),
                AgentQuickActionEntry(label: "Mystery", prompt: "Something.", icon: "not.a.symbol.zzqx"),
            ], keepsAnyDrawableIcon: false)
        #expect(actions.map(\.icon) == ["sparkles"])
        #expect(notes.contains { $0.contains("skipped 1") })
        #expect(notes.contains { $0.contains("not.a.symbol.zzqx") && $0.contains("sparkles") })
    }

    @Test func templatesCarryStartersOnlyAsActions() {
        var source = agent(own: starters(2))
        source.name = "Template Probe"
        let template = Template.make(from: source)
        #expect(template.agent.quickActions == nil)
        #expect(template.quickActions?.map(\.text) == ["Own 1", "Own 2"])
    }
}

@Suite(.serialized)
@MainActor
struct ConfigQuickActionsApplyTests {
    private func document(_ name: String, _ quickActions: [AgentQuickActionEntry]?) -> OsaurusConfigDocument {
        var entry = AgentEntry(name: name)
        entry.quickActions = quickActions
        var document = OsaurusConfigDocument()
        document.agents = [entry]
        return document
    }

    private func withAgent(
        own: [AgentQuickAction]?, _ body: @MainActor (Agent) async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            var agent = AgentManager.shared.create(
                name: "Action Bar Probe \(UUID().uuidString.prefix(6))",
                description: "Exercises Action Bar configuration in this isolated test.", systemPrompt: "")
            agent.chatQuickActions = own
            AgentManager.shared.update(agent)
            do {
                try await body(agent)
            } catch {
                _ = await AgentManager.shared.delete(id: agent.id)
                throw error
            }
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    private func stored(_ agent: Agent) -> Agent? { AgentManager.shared.agent(for: agent.id) }

    @Test func chatPlanMatchesApply() async throws {
        let own = starters(3)
        try await withAgent(own: own) { agent in
            let doc = document(agent.name, entries(6))
            let plan = try ConfigPlanner.plan(document: doc, prune: false, quickActions: .addOnly)
            let changes = try #require(plan.actions.first { $0.target == agent.name }?.changes)
            #expect(changes.contains("quick_actions: add 4 (New 1, New 2, New 3, New 4); 3 existing kept"), "\(changes)")
            #expect(plan.notes.contains { $0.contains("New 5, New 6") })

            let results = await ConfigApplier.apply(document: doc, prune: false, options: .chat)
            #expect(results.allSatisfy { $0.status != .failed }, "\(results)")
            let message = results.first { $0.target == agent.name }?.message ?? ""
            #expect(message.contains("added 4 (New 1, New 2, New 3, New 4) and kept the 3 existing"), "\(message)")
            #expect(message.contains("the Action Bar now has 7"), "\(message)")
            #expect(message.contains("General → Action Bar"), "\(message)")
            let after = try #require(stored(agent)?.chatQuickActions)
            #expect(Array(after.prefix(3)) == own)
            #expect(after.dropFirst(3).map(\.text) == ["New 1", "New 2", "New 3", "New 4"])

            let again = try ConfigPlanner.plan(document: doc, prune: false, quickActions: .addOnly)
            let againChanges = again.actions.first { $0.target == agent.name }?.changes ?? []
            #expect(againChanges.contains("quick_actions: add 1 (New 5); 7 existing kept"), "\(againChanges)")
            _ = await ConfigApplier.apply(document: doc, prune: false, options: .chat)
            #expect(stored(agent)?.chatQuickActions?.count == ConfigQuickActions.maxStarters)

            let full = try ConfigPlanner.plan(document: doc, prune: false, quickActions: .addOnly)
            let fullChanges = full.actions.first { $0.target == agent.name }?.changes ?? []
            #expect(!fullChanges.contains { $0.hasPrefix("quick_actions") }, "\(fullChanges)")
            #expect(full.notes.contains { $0.contains("Action Bar is full") })
        }
    }

    @Test func pruneFromChatStillNeverRemovesAStarter() async throws {
        let own = starters(5)
        try await withAgent(own: own) { agent in
            let absent = try ConfigPlanner.plan(document: document(agent.name, nil), prune: true, quickActions: .addOnly)
            #expect(!(absent.actions.first { $0.target == agent.name }?.changes ?? []).contains { $0.hasPrefix("quick_actions") })
            let empty = try ConfigPlanner.plan(document: document(agent.name, []), prune: true, quickActions: .addOnly)
            #expect(!(empty.actions.first { $0.target == agent.name }?.changes ?? []).contains { $0.hasPrefix("quick_actions") })

            _ = await ConfigApplier.apply(document: document(agent.name, nil), prune: false, options: .default)
            #expect(stored(agent)?.chatQuickActions == own, "an absent list leaves the starters alone")
        }
    }

    @Test func exportedTwelveStartersLandExactlyAndReapplyChangesNothing() async throws {
        let own = starters(12)
        try await withAgent(own: own) { agent in
            let exported = ConfigExporter.export(sections: [.agents])
            let entry = try #require(exported.agents?.first { $0.name == agent.name })
            #expect(entry.quickActions?.count == 12)
            let replan = try ConfigPlanner.plan(document: exported, prune: false)
            #expect(!replan.actions.contains { $0.target == agent.name }, "\(replan.actions)")

            var cleared = try #require(stored(agent))
            cleared.chatQuickActions = nil
            AgentManager.shared.update(cleared)
            var document = OsaurusConfigDocument()
            document.agents = [entry]
            _ = await ConfigApplier.apply(document: document, prune: false, caller: .adminAPI)
            #expect(stored(agent)?.chatQuickActions?.map(\.text) == own.map(\.text))
            let once = stored(agent)?.chatQuickActions
            _ = await ConfigApplier.apply(document: document, prune: false, caller: .adminAPI)
            #expect(stored(agent)?.chatQuickActions == once)
        }
    }

    @Test func bundleImportOptionsIgnoreTheDocumentList() async throws {
        let own = starters(2)
        try await withAgent(own: own) { agent in
            _ = await ConfigApplier.apply(document: document(agent.name, entries(3)), prune: false, options: .bundleImport)
            #expect(stored(agent)?.chatQuickActions == own)
        }
    }

    @Test func aRevertSetsTheVersionsStarters() async throws {
        try await withAgent(own: starters(6)) { agent in
            let version = starters(2)
            let doc = document(
                agent.name, version.map { AgentQuickActionEntry(label: $0.text, prompt: $0.prompt, icon: $0.icon) })
            let plan = try ConfigPlanner.plan(document: doc, prune: false, quickActions: .exact)
            let changes = plan.actions.first { $0.target == agent.name }?.changes ?? []
            #expect(changes.contains { $0.contains("remove 4 (Own 3, Own 4, Own 5, Own 6)") }, "\(changes)")
            _ = await ConfigApplier.apply(document: doc, prune: false, options: .default)
            #expect(stored(agent)?.chatQuickActions?.map(\.text) == ["Own 1", "Own 2"])
        }
    }
}
