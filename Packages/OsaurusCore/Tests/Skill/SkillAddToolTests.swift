//
//  SkillAddToolTests.swift
//  osaurusTests
//
//  Agents may suggest a catalog skill when nothing installed fits; a person
//  approves every add, and runs nobody is watching never see the offer.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SkillAddToolTests {

    @Test
    func looseCatalogSearchReadsAgentSentences() {
        let entries = [
            SkillCatalogTests.entry("pdf", summary: "Fill and merge PDF forms"),
            SkillCatalogTests.entry("docx", summary: "Word documents"),
        ]
        let sentence = "help me fill out a pdf form"
        #expect(SkillCatalogSearch.search(sentence, in: entries).isEmpty)
        #expect(SkillCatalogSearch.search(sentence, in: entries, loose: true).map(\.entry.name) == ["pdf"])
        // Description-only overlap is not enough for a suggestion.
        #expect(SkillCatalogSearch.search("merge forms", in: entries, loose: true).isEmpty)
    }

    @Test @MainActor
    func searchOffersCatalogSkillsOnlyWhenAPersonIsPresent() async throws {
        try await Self.withCatalog { agent in
            let query = #"{"queries": ["fill out a pdf form"]}"#
            let present = try await Self.asPerson(agent) {
                try await CapabilitiesDiscoverTool().execute(argumentsJSON: query)
            }
            #expect(present.contains("example/skills/skills/pdf"))
            #expect(present.contains("not installed"))
            #expect(present.contains("callable NOW by name): add_skill"))

            let background = try await ChatExecutionContext.$currentAgentId.withValue(agent) {
                try await CapabilitiesDiscoverTool().execute(argumentsJSON: query)
            }
            #expect(!background.contains("not installed"))

            SkillCatalogService.shared.agentSuggestionsEnabled = false
            let switchedOff = try await Self.asPerson(agent) {
                try await CapabilitiesDiscoverTool().execute(argumentsJSON: query)
            }
            #expect(!switchedOff.contains("not installed"))

            SkillCatalogService.shared.agentSuggestionsEnabled = true
            var withoutSkills = try #require(AgentManager.shared.agent(for: agent))
            withoutSkills.settings.skillsEnabled = false
            AgentManager.shared.update(withoutSkills)
            let skillsOff = try await Self.asPerson(agent) {
                try await CapabilitiesDiscoverTool().execute(argumentsJSON: query)
            }
            #expect(!skillsOff.contains("not installed"))
            #expect(!skillsOff.contains(SkillAddTool.toolName))
        }
    }

    @Test @MainActor
    func enabledListPointsAtCatalogSearchOnlyWhenAddsAreOffered() async throws {
        try await Self.withCatalog { agent in
            let present = await Self.asPerson(agent) {
                await CapabilitiesDiscoverTool.listEnabledCapabilities(page: 1, agentId: agent, tool: "capabilities")
            }
            #expect(present.contains("catalog skills you can add"))

            let background = await CapabilitiesDiscoverTool.listEnabledCapabilities(
                page: 1, agentId: agent, tool: "capabilities")
            #expect(!background.contains("catalog skills"))
        }
    }

    @Test @MainActor
    func orchestratorNeverGetsSuggestions() async throws {
        try await Self.withCatalog { _ in
            let allowed = await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                await MainActor.run { SkillAddTool.suggestionsAllowed(agentId: Agent.defaultId) }
            }
            #expect(!allowed)
        }
    }

    @Test @MainActor
    func approvalCardShowsCatalogFacts() async throws {
        try await Self.withCatalog { _ in
            let facts = try #require(
                await SkillAddTool().approvalFacts(
                    argumentsJSON: #"{"skill": "example/skills/skills/pdf", "reason": "The user has a form"}"#))
            #expect(facts.contains("\"publisher\":\"Example Co\""))
            #expect(facts.contains("Fill and merge PDF forms"))
            #expect(facts.contains("The user has a form"))
            #expect(await SkillAddTool().approvalFacts(argumentsJSON: #"{"skill": "nope"}"#) == nil)
        }
    }

    @Test @MainActor
    func addReturnsTheSkillLoadedAndExtendsALimitedAgent() async throws {
        try await Self.withCatalog { agentId in
            var agent = try #require(AgentManager.shared.agent(for: agentId))
            agent.skillNames = ["something-else"]
            AgentManager.shared.update(agent)
            let folder = try SkillCatalogTests.makeSkillFolder(name: "pdf", extraFiles: ["forms.md": "# Forms"])
            defer { try? FileManager.default.removeItem(at: folder) }
            let installed = try await SkillManager.shared.installSkill(
                fromDirectory: folder, source: SkillSource(repo: "Example/Skills", path: "skills/pdf", commit: "c1"))

            let result = try await Self.asPerson(agentId) {
                try await SkillAddTool().execute(argumentsJSON: #"{"skill": "example/skills/skills/pdf"}"#)
            }
            #expect(result.contains("Added skill"))
            #expect(result.contains("Do the thing."))
            #expect(result.contains("file/\(installed.name)/forms.md"))
            let updated = try #require(AgentManager.shared.agent(for: agentId))
            #expect(updated.allowsSkill(installed))

            let refused = try await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                try await SkillAddTool().execute(argumentsJSON: #"{"skill": "example/skills/skills/pdf"}"#)
            }
            #expect(refused.contains("not available in this conversation"))
        }
    }

    @Test @MainActor
    func locallyServedCollectionAddsWithoutGitHub() async throws {
        try await Self.withCatalog { agentId in
            let folder = try SkillCatalogTests.makeSkillFolder(name: "invoice-check", extraFiles: ["rules.md": "# Rules"])
            let repoRoot = folder.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: repoRoot) }
            let catalog = SkillCatalogService.shared
            let collection = SkillCatalogCollection(
                repo: "Local/Fixtures", title: "Fixtures", publisher: "Local", shape: .skills)
            #expect(catalog.serveLocally(collection, from: repoRoot) == 1)
            let id = "local/fixtures/invoice-check"
            #expect(catalog.entry(id: id)?.files.contains("rules.md") == true)

            let result = try await Self.asPerson(agentId) {
                try await SkillAddTool().execute(argumentsJSON: #"{"skill": "local/fixtures/invoice-check"}"#)
            }
            #expect(result.contains("Added skill"))
            let added = try #require(SkillManager.shared.skills.first { $0.source?.repo == "Local/Fixtures" })
            #expect(added.source?.path == "invoice-check")
            #expect(FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("invoice-check/SKILL.md").path))

            catalog.stopServingLocally(repo: "Local/Fixtures")
            #expect(catalog.entry(id: id) == nil)
            #expect(!catalog.collections.contains { $0.id == "local/fixtures" })
            #expect(SkillManager.shared.skill(for: added.id) != nil)
        }
    }

    @Test
    func delegatedRunsCannotUseAddSkill() {
        #expect(TextSubagentKind.isExcludedChildTool(SkillAddTool.toolName))
        #expect(ToolRegistry.onDemandBuiltInToolNames.contains(SkillAddTool.toolName))
        #expect(ToolRegistry.externallyDeniedHostToolNames.contains(SkillAddTool.toolName))
    }

    // MARK: - Fixtures

    @MainActor
    static func asPerson<T: Sendable>(_ agentId: UUID, _ body: () async throws -> T) async rethrows -> T {
        try await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
            try await ChatExecutionContext.$currentAgentId.withValue(agentId) { try await body() }
        }
    }

    /// Temp storage, a catalog with one `pdf` skill swapped in as `shared`,
    /// and a custom agent.
    static func withCatalog(_ body: @Sendable @MainActor (UUID) async throws -> Void) async throws {
        try await SkillCatalogTests.withTempStorage {
            SkillCatalogStore.saveIndex(
                SkillCatalogIndex(
                    repo: "Example/Skills", commit: "c1", branch: "c1", checkedAt: Date(),
                    entries: [
                        SkillCatalogTests.entry("pdf", summary: "Fill and merge PDF forms"),
                        SkillCatalogTests.entry("docx", summary: "Word documents"),
                    ],
                    packs: [:]))
            let previous = SkillCatalogService.shared
            SkillCatalogService.shared = SkillCatalogService(bundledList: SkillCatalogTests.bundledFixture)
            var agent = Agent(name: "Suggester \(UUID().uuidString.prefix(6))", systemPrompt: "")
            agent.settings.skillsEnabled = true
            AgentManager.shared.add(agent)
            let result: Result<Void, Error>
            do {
                try await body(agent.id)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            _ = await AgentManager.shared.delete(id: agent.id)
            SkillCatalogService.shared = previous
            try result.get()
        }
    }
}
