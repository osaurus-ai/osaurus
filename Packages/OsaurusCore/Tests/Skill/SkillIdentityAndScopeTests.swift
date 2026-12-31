//
//  SkillIdentityAndScopeTests.swift
//  OsaurusCoreTests
//
//  Same-named skills from different places (your own `pdf`, a pack's `pdf`)
//  must coexist on disk, each reachable by an exact id, and an agent's
//  allow-list must decide what search, load and the manifest can see —
//  including group entries for a whole pack or collection.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SkillIdentityAndScopeTests {

    // MARK: - Pure matching

    private let packSkill = Skill(
        name: "Pdf", directoryName: "pdf-2", pluginId: "github:anthropics/claude-plugins-official/document-skills")
    private let addedSkill = Skill(
        name: "Changelog", directoryName: "changelog", source: SkillSource(repo: "Example/Skills", path: "changelog"))
    private let userSkill = Skill(name: "Pdf", directoryName: "pdf")

    @Test
    func qualifiedNamesAreReadableAndDistinct() throws {
        #expect(userSkill.qualifiedName == "user/pdf")
        #expect(packSkill.qualifiedName == "document-skills/pdf-2")
        #expect(addedSkill.qualifiedName == "example/changelog")
        let builtIn = try #require(Skill.builtInSkills.first { $0.directoryName == "web-researcher" })
        #expect(builtIn.qualifiedName == "builtin/web-researcher")
    }

    @Test
    func originRepoComesFromSourceOrPluginId() {
        #expect(packSkill.originRepo == "anthropics/claude-plugins-official")
        #expect(addedSkill.originRepo == "Example/Skills")
        #expect(userSkill.originRepo == nil)
    }

    @Test
    func groupEntriesMatchWholePacksAndCollections() {
        #expect(packSkill.matchesAllowListEntry("pack:github:anthropics/claude-plugins-official/document-skills"))
        #expect(!userSkill.matchesAllowListEntry("pack:github:anthropics/claude-plugins-official/document-skills"))
        #expect(packSkill.matchesAllowListEntry("collection:anthropics/claude-plugins-official"))
        #expect(addedSkill.matchesAllowListEntry("collection:example/skills"))
        #expect(!addedSkill.matchesAllowListEntry("collection:example/other"))
        #expect(!addedSkill.matchesAllowListEntry("collection:"))
    }

    @Test
    func qualifiedEntriesMatchExactlyOneOfTwoSameNamedSkills() {
        #expect(userSkill.matchesAllowListEntry("user/pdf"))
        #expect(!packSkill.matchesAllowListEntry("user/pdf"))
        // A display name still names both, as before.
        #expect(userSkill.matchesAllowListEntry("Pdf") && packSkill.matchesAllowListEntry("Pdf"))
    }

    @Test
    func allowListKeysKeepGroupsAndQualifiedNamesVerbatim() {
        #expect(SkillScope.allowListKey(for: "Code Review") == "code-review")
        #expect(SkillScope.allowListKey(for: " Pack:GitHub:a/b/c ") == "pack:github:a/b/c")
        #expect(SkillScope.allowListKey(for: "pack:github:ab/c") != SkillScope.allowListKey(for: "pack:github:a/bc"))
        #expect(SkillScope.allowListKey(for: "user/pdf") == "user/pdf")
    }

    @Test
    func capabilityNamesQualifyOnlyCollisions() {
        let names = SkillScope.capabilityNames(for: [userSkill, packSkill, addedSkill])
        #expect(names[userSkill.id] == "user/pdf")
        #expect(names[packSkill.id] == "document-skills/pdf-2")
        #expect(names[addedSkill.id] == "Changelog")
    }

    // MARK: - Library

    @Test @MainActor
    func sameNamedSkillsCoexistOnDisk() async throws {
        try await Self.withTempSkillStorage {
            let mine = await SkillManager.shared.create(
                name: "pdf", description: "Mine", instructions: "Marker: mine.")
            var fromPack = Skill(name: "pdf", description: "Pack", instructions: "Marker: pack.")
            fromPack.pluginId = "github:example/plugins/docs"
            let imported = await SkillManager.shared.importSkillsPreservingPluginId([fromPack])
            let packCopy = try #require(imported.first)

            await SkillManager.shared.refresh()
            let reloadedMine = try #require(SkillManager.shared.skill(for: mine.id))
            let reloadedPack = try #require(SkillManager.shared.skill(for: packCopy.id))
            #expect(reloadedMine.instructions == "Marker: mine.")
            #expect(reloadedPack.instructions == "Marker: pack.")
            #expect(reloadedMine.directoryName != reloadedPack.directoryName)
            #expect(packCopy.directoryName == reloadedPack.directoryName)

            // Re-importing the pack skill reuses its own folder.
            let again = await SkillManager.shared.importSkillsPreservingPluginId([fromPack])
            #expect(again.first?.id == packCopy.id)
            #expect(again.first?.directoryName == reloadedPack.directoryName)
            await SkillManager.shared.refresh()
            #expect(SkillManager.shared.skills(named: "pdf").count == 2)
        }
    }

    @Test @MainActor
    func qualifiedLoadReachesTheShadowedSkill() async throws {
        try await Self.withTempSkillStorage {
            _ = await SkillManager.shared.create(name: "pdf", description: "Mine", instructions: "Marker: mine.")
            var fromPack = Skill(name: "pdf", description: "Pack", instructions: "Marker: pack.")
            fromPack.pluginId = "github:example/plugins/docs"
            _ = await SkillManager.shared.importSkillsPreservingPluginId([fromPack])
            await SkillManager.shared.refresh()

            let pack = try #require(SkillManager.shared.skills(named: "pdf").first { $0.isFromPlugin })
            #expect(SkillManager.shared.skill(named: pack.qualifiedName)?.id == pack.id)

            let tool = CapabilitiesLoadTool()
            let result = try await tool.execute(
                argumentsJSON: "{\"ids\": [\"skill/\(pack.qualifiedName)\"]}")
            #expect(result.contains("Marker: pack."))
            #expect(!result.contains("Marker: mine."))
            #expect(result.contains("skill/user/pdf"))
        }
    }

    @Test @MainActor
    func scopedLookupNeverPicksASkillOutsideTheList() async throws {
        try await Self.withTempSkillStorage {
            _ = await SkillManager.shared.create(name: "pdf", description: "Mine", instructions: "Marker: mine.")
            var fromPack = Skill(name: "pdf", description: "Pack", instructions: "Marker: pack.")
            fromPack.pluginId = "github:example/plugins/docs"
            _ = await SkillManager.shared.importSkillsPreservingPluginId([fromPack])
            await SkillManager.shared.refresh()

            var agent = AgentManager.newCustomAgentRecord(name: "Scoped")
            agent.skillNames = ["pack:github:example/plugins/docs"]
            // Unscoped precedence picks the user's skill; scoped, the pack's.
            #expect(SkillManager.shared.skill(named: "pdf")?.isFromPlugin == false)
            #expect(SkillManager.shared.skill(named: "pdf", allowedBy: agent)?.isFromPlugin == true)
            agent.skillNames = []
            #expect(SkillManager.shared.skill(named: "pdf", allowedBy: agent) == nil)
        }
    }

    @Test @MainActor
    func skillSearchRanksOnlyWithinTheAllowedSet() async throws {
        try await Self.withTempSkillStorage {
            let inScope = await SkillManager.shared.create(
                name: "Invoice Helper", description: "Prepare invoice spreadsheets", keywords: ["invoice"])
            let outOfScope = await SkillManager.shared.create(
                name: "Invoice Auditor", description: "Audit invoice totals", keywords: ["invoice"])

            let scoped = await SkillSearchService.shared.search(
                query: "invoice", topK: 5, threshold: 0.0, allowedSkillIds: [inScope.id])
            #expect(scoped.map(\.skill.id) == [inScope.id])
            #expect(!scoped.contains { $0.skill.id == outOfScope.id })

            let none = await SkillSearchService.shared.search(
                query: "invoice", topK: 5, threshold: 0.0, allowedSkillIds: [])
            #expect(none.isEmpty)
        }
    }

    // MARK: - Plugin skills

    private static let fetchPlugin = "osaurus.fetch"

    /// A plugin's `SKILL.md` without an id, as each launch parses it.
    private static func parsedFetchSkill(_ body: String = "Fetch pages.") throws -> Skill {
        var skill = try Skill.parseAnyFormat(
            from: "---\nname: osaurus-fetch\ndescription: Fetch pages\n---\n\n\(body)\n")
        skill.pluginId = fetchPlugin
        return skill
    }

    private static func folders() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: OsaurusPaths.skills().path)
            .filter { $0.hasPrefix("osaurus-fetch") }.sorted()
    }

    @Test @MainActor
    func aPluginSkillWithoutAnIdIsRegisteredOnceAcrossLaunches() async throws {
        try await Self.withTempSkillStorage {
            await SkillManager.shared.registerPluginSkill(try Self.parsedFetchSkill())
            let first = try #require(SkillManager.shared.pluginSkills(for: Self.fetchPlugin).first)

            // The next launch registers before anything was read from disk.
            SkillManager.shared._unloadForTests()
            await SkillManager.shared.registerPluginSkill(try Self.parsedFetchSkill("Fetch pages faster."))

            let skills = SkillManager.shared.pluginSkills(for: Self.fetchPlugin)
            #expect(skills.map(\.id) == [first.id])
            #expect(skills.first?.instructions.contains("faster") == true)
            #expect(try Self.folders() == ["osaurus-fetch"])
        }
    }

    @Test @MainActor
    func copiesFromEarlierLaunchesAreRemovedAndAgentsKeepTheSkill() async throws {
        try await Self.withTempSkillStorage {
            let original = try Self.parsedFetchSkill()
            for skill in [original, try Self.parsedFetchSkill(), try Self.parsedFetchSkill()] {
                await SkillStore.save(skill)
            }
            await SkillManager.shared.refresh()
            #expect(try Self.folders() == ["osaurus-fetch", "osaurus-fetch-2", "osaurus-fetch-3"])
            let last = try #require(SkillManager.shared.skills.first { $0.directoryName == "osaurus-fetch-3" })

            var agent = Agent(name: "Fetcher")
            agent.skillNames = [last.qualifiedName, "user/other"]
            AgentManager.shared.add(agent)

            await SkillManager.shared.registerPluginSkill(try Self.parsedFetchSkill())

            let kept = SkillManager.shared.pluginSkills(for: Self.fetchPlugin)
            #expect(kept.map(\.id) == [original.id])
            #expect(try Self.folders() == ["osaurus-fetch"])
            let updated = AgentManager.shared.agent(for: agent.id)
            #expect(updated?.skillNames == ["\(last.originKey)/osaurus-fetch", "user/other"])
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test @MainActor
    func yourOwnSkillWithThePluginSkillsNameIsLeftAlone() async throws {
        try await Self.withTempSkillStorage {
            let mine = await SkillManager.shared.create(name: "osaurus-fetch", instructions: "Mine.")
            await SkillManager.shared.registerPluginSkill(try Self.parsedFetchSkill())
            await SkillManager.shared.registerPluginSkill(try Self.parsedFetchSkill())

            #expect(SkillManager.shared.skill(for: mine.id)?.instructions == "Mine.")
            #expect(SkillManager.shared.pluginSkills(for: Self.fetchPlugin).count == 1)
            #expect(try Self.folders() == ["osaurus-fetch", "osaurus-fetch-2"])
        }
    }

    // MARK: - Fixtures

    private static func withTempSkillStorage(
        _ body: @Sendable @MainActor () async throws -> Void
    ) async throws {
        try await StoragePathsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-skill-identity-\(UUID().uuidString)"
            )
            let previousRoot = OsaurusPaths.overrideRoot
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            OsaurusPaths.overrideRoot = root
            await SkillManager.shared.refresh()

            let result: Result<Void, Error>
            do {
                try await body()
                result = .success(())
            } catch {
                result = .failure(error)
            }

            OsaurusPaths.overrideRoot = previousRoot
            try? FileManager.default.removeItem(at: root)
            await SkillManager.shared.refresh()
            try result.get()
        }
    }
}
