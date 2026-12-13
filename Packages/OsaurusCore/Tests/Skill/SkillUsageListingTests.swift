//
//  SkillUsageListingTests.swift
//  osaurusTests
//
//  The prompt's skills list: ordered by the agent's own recent use, and
//  capped short on the lean path.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SkillUsageListingTests {

    @Test @MainActor
    func usageIsPerAgentAndPersists() async throws {
        try await SkillCatalogTests.withTempStorage {
            let store = SkillUsageStore.shared
            let agentA = UUID()
            let agentB = UUID()
            let skill = UUID()
            let earlier = Date(timeIntervalSince1970: 1_000)
            store.record(skillId: skill, agentId: agentA, at: earlier)
            store.record(skillId: UUID(), agentId: agentB)
            store.record(skillId: skill, agentId: nil)

            #expect(store.lastUsed(by: agentA) == [skill: earlier])
            #expect(store.lastUsed(by: agentB).count == 1)
            let file = OsaurusPaths.skills().appendingPathComponent("usage.json")
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test @MainActor
    func usageKeepsOnlyTheMostRecentEntries() async throws {
        try await SkillCatalogTests.withTempStorage {
            let store = SkillUsageStore.shared
            let agent = UUID()
            let base = Date(timeIntervalSince1970: 10_000)
            var ids: [UUID] = []
            for offset in 0...SkillUsageStore.maxPerAgent {
                let id = UUID()
                ids.append(id)
                store.record(skillId: id, agentId: agent, at: base.addingTimeInterval(Double(offset)))
            }
            let kept = store.lastUsed(by: agent)
            #expect(kept.count == SkillUsageStore.maxPerAgent)
            #expect(kept[ids[0]] == nil)
            #expect(kept[ids.last!] != nil)
        }
    }

    @Test @MainActor
    func manifestListsRecentlyUsedSkillsFirst() async throws {
        try await SkillCatalogTests.withTempStorage {
            let agent = UUID()
            let baseline = SystemPromptComposer.deriveEnabledManifest(agentId: agent)
            let names = try #require(baseline.last?.skills.map(\.name))
            try #require(names.count >= 2)
            #expect(names == names.sorted())

            let last = try #require(names.last)
            let lastSkill = try #require(SkillManager.shared.skills.first { $0.name == last })
            let ordered = SystemPromptComposer.deriveEnabledManifest(
                agentId: agent, skillRecency: [lastSkill.id: Date()])
            #expect(ordered.last?.skills.first?.name == last)
            #expect(ordered.last?.skills.count == names.count)
        }
    }

    @Test
    func leanCapShowsTwelveThenSearchLine() throws {
        let skills = (1...15).map {
            SystemPromptTemplates.ManifestCapability(name: String(format: "skill-%02d", $0), description: "d")
        }
        let rendered = try #require(
            SystemPromptTemplates.enabledCapabilitiesManifest(
                groups: [.init(pluginDisplay: "Skills (no plugin)", skills: skills, tools: [])],
                skillCap: SystemPromptTemplates.leanManifestSkillCap
            )
        )
        #expect(rendered.contains("skill/skill-12"))
        #expect(!rendered.contains("skill/skill-13"))
        #expect(rendered.contains("+3 more skill(s)"))
    }
}
