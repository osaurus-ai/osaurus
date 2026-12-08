//
//  ConfigQuickActionsTests.swift
//  OsaurusCoreTests
//
//  `agents[].quick_actions` and `show_action_bar`: a saved agent's own
//  starters are only ever appended to, never removed, replaced, or
//  reordered; a New Agent draft takes the list as its set.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ConfigQuickActionsSchemaTests {
    @Test func theManifestAndYAMLKnowTheKeys() throws {
        let keys = ConfigManifest.knownKeys["agents[]"] ?? []
        #expect(keys.contains("quick_actions") && keys.contains("show_action_bar"))
        #expect(ConfigManifest.knownKeys["agents[].quick_actions[]"] == ["label", "prompt", "icon"])
        let decoded = try ConfigYAML.decode(
            """
            agents:
              - name: Trainer
                show_action_bar: true
                quick_actions:
                  - label: Plan My Meals
                    prompt: Help me plan my meals for the next 7 days.
                    icon: fork.knife
            """)
        let entry = try #require(decoded.agents?.first)
        #expect(entry.showActionBar == true)
        #expect(entry.quickActions == [.init(label: "Plan My Meals", prompt: "Help me plan my meals for the next 7 days.", icon: "fork.knife")])
    }

    @Test func nullIsNotAListOfStarters() {
        #expect(throws: (any Error).self) {
            try ConfigYAML.decode("agents:\n  - name: Trainer\n    quick_actions: null\n")
        }
    }

    @Test func resolvingDropsBlanksCapsAndFixesIcons() {
        var entries = [
            AgentQuickActionEntry(label: " ", prompt: "No label"),
            AgentQuickActionEntry(label: "Lift", prompt: "Plan a lifting session.", icon: "barbell"),
            AgentQuickActionEntry(label: "Mystery", prompt: "Something.", icon: "not.a.symbol.zzqx"),
            AgentQuickActionEntry(label: "Meals", prompt: "Plan meals."),
        ]
        entries += (1...8).map { AgentQuickActionEntry(label: "Extra \($0)", prompt: "Extra \($0).", icon: "star") }
        let (actions, notes) = AgentQuickActionEntry.resolved(entries)
        #expect(actions.count == AgentQuickActionEntry.maxPerEntry)
        #expect(actions.first?.text == "Lift")
        #expect(actions.first?.icon == "dumbbell")
        #expect(actions[1].icon == AgentQuickActionEntry.fallbackIcon)
        #expect(actions[2].icon == "fork.knife", "an empty icon follows the label")
        #expect(notes.contains { $0.contains("barbell") && $0.contains("dumbbell") })
        #expect(notes.contains { $0.contains("skipped 1") })
        #expect(notes.contains { $0.contains("first 8 of 11") })
    }
}

@Suite(.serialized)
@MainActor
struct ConfigQuickActionsApplyTests {
    private static func own(_ count: Int) -> [AgentQuickAction] {
        (1...count).map { AgentQuickAction(icon: "wrench.and.screwdriver", text: "MCP \($0)", prompt: "Use MCP tool \($0) the right way.") }
    }

    private static let suggested = [
        AgentQuickActionEntry(label: "Plan My Meals", prompt: "Help me plan my meals for the next 7 days.", icon: "fork.knife"),
        AgentQuickActionEntry(label: "Build a Workout", prompt: "Build me a 45 minute strength workout.", icon: "dumbbell"),
        AgentQuickActionEntry(label: "Track Progress", prompt: "Review my progress this month.", icon: "chart.line.uptrend.xyaxis"),
        AgentQuickActionEntry(label: "Recovery Day", prompt: "Plan an active recovery day.", icon: "figure.walk"),
    ]

    private func document(_ name: String, _ configure: (inout AgentEntry) -> Void) -> OsaurusConfigDocument {
        var entry = AgentEntry(name: name)
        configure(&entry)
        var document = OsaurusConfigDocument()
        document.agents = [entry]
        return document
    }

    private func withAgent(
        quickActions: [AgentQuickAction]?, hidden: Bool? = nil,
        _ body: @MainActor (Agent) async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            var agent = AgentManager.shared.create(
                name: "Action Bar Probe \(UUID().uuidString.prefix(6))",
                description: "Exercises Action Bar configuration in this isolated test.", systemPrompt: "")
            agent.chatQuickActions = quickActions
            agent.chatQuickActionsHidden = hidden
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

    @Test func appendingKeepsEveryExistingStarterInOrderWithItsId() async throws {
        let existing = Self.own(12)
        try await withAgent(quickActions: existing) { agent in
            let doc = document(agent.name) { $0.quickActions = Self.suggested }
            let plan = try ConfigPlanner.plan(document: doc, prune: false)
            let action = try #require(plan.actions.first { $0.target == agent.name })
            #expect(action.changes.contains { $0.hasPrefix("quick_actions: add 4 (Plan My Meals") && $0.hasSuffix("12 existing kept") }, "\(action.changes)")

            let results = await ConfigApplier.apply(document: doc, prune: false)
            #expect(results.allSatisfy { $0.status != .failed }, "\(results)")
            let after = try #require(stored(agent)?.chatQuickActions)
            #expect(after.count == 16)
            #expect(Array(after.prefix(12)) == existing)
            #expect(after.suffix(4).map(\.text) == Self.suggested.map(\.label))
        }
    }

    @Test func applyingTheSameStartersAgainAddsNothing() async throws {
        try await withAgent(quickActions: Self.own(3)) { agent in
            let doc = document(agent.name) { $0.quickActions = Self.suggested }
            _ = await ConfigApplier.apply(document: doc, prune: false)
            let once = stored(agent)?.chatQuickActions
            let replan = try ConfigPlanner.plan(document: doc, prune: false)
            #expect(!replan.actions.contains { $0.target == agent.name }, "\(replan.actions)")
            _ = await ConfigApplier.apply(document: doc, prune: false)
            #expect(stored(agent)?.chatQuickActions == once)
            #expect(once?.count == 7)
        }
    }

    @Test func anEmptyListRemovesNothingAndSaysWhere() async throws {
        let existing = Self.own(12)
        try await withAgent(quickActions: existing) { agent in
            let results = await ConfigApplier.apply(document: document(agent.name) { $0.quickActions = [] }, prune: false)
            #expect(stored(agent)?.chatQuickActions == existing)
            #expect(results.contains { $0.message?.contains("Agents page") == true }, "\(results)")
        }
    }

    @Test func anAgentOnTheDefaultsTakesTheList() async throws {
        try await withAgent(quickActions: nil) { agent in
            let doc = document(agent.name) { $0.quickActions = Self.suggested }
            let plan = try ConfigPlanner.plan(document: doc, prune: false)
            #expect(plan.actions.first { $0.target == agent.name }?.changes.contains { $0.contains("replaces the default starters") } == true)
            _ = await ConfigApplier.apply(document: doc, prune: false)
            #expect(stored(agent)?.chatQuickActions?.map(\.text) == Self.suggested.map(\.label))
        }
    }

    @Test func hidingKeepsTheStartersAndExportRoundTrips() async throws {
        let existing = Self.own(5)
        try await withAgent(quickActions: existing) { agent in
            let hide = document(agent.name) { $0.showActionBar = false }
            let plan = try ConfigPlanner.plan(document: hide, prune: false)
            #expect(plan.actions.first { $0.target == agent.name }?.changes.contains("show_action_bar: true -> false") == true)
            _ = await ConfigApplier.apply(document: hide, prune: false)
            #expect(stored(agent)?.isActionBarHidden == true)
            #expect(stored(agent)?.chatQuickActions == existing)

            let exported = ConfigExporter.export(sections: [.agents])
            let entry = try #require(exported.agents?.first { $0.name == agent.name })
            #expect(entry.showActionBar == false)
            #expect(entry.quickActions?.map(\.label) == existing.map(\.text))
            let replan = try ConfigPlanner.plan(document: exported, prune: false)
            #expect(!replan.actions.contains { $0.target == agent.name }, "\(replan.actions)")

            _ = await ConfigApplier.apply(document: document(agent.name) { $0.quickActions = Self.suggested }, prune: false)
            #expect(stored(agent)?.isActionBarHidden == true, "appending keeps a hidden bar hidden")
            _ = await ConfigApplier.apply(document: document(agent.name) { $0.showActionBar = true }, prune: false)
            #expect(stored(agent)?.isActionBarHidden == false)
            #expect(stored(agent)?.chatQuickActions?.count == 9)
        }
    }

    @Test func aDraftTakesTheListAsItsSet() throws {
        var draft = AgentManager.newCustomAgentRecord(name: "Trainer", description: "", systemPrompt: "")
        draft.chatQuickActions = Self.own(2)
        var entry = AgentEntry(name: "Trainer")
        entry.quickActions = Self.suggested
        _ = try ConfigApplier.patchDraft(&draft, with: entry)
        #expect(draft.chatQuickActions?.map(\.text) == Self.suggested.map(\.label))
    }

    @Test func aTemplateCarriesStartersOnceAsActions() async throws {
        try await withAgent(quickActions: Self.own(2)) { agent in
            let template = Template.make(from: try #require(stored(agent)))
            #expect(template.agent.quickActions == nil)
            #expect(template.quickActions?.map(\.text) == ["MCP 1", "MCP 2"])
        }
    }
}
