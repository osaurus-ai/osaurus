//
//  SkillChooserTests.swift
//  osaurusTests
//
//  The agent skill chooser groups skills by pack and collection; one tick
//  lists the whole group, so later additions are included.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct SkillChooserTests {
    private static let pack = "github:example/plugins/docs"
    private let packPdf = Skill(name: "pdf", directoryName: "pdf-2", pluginId: SkillChooserTests.pack)
    private let packDocx = Skill(name: "docx", directoryName: "docx", pluginId: SkillChooserTests.pack)
    private let changelog = Skill(
        name: "Changelog", directoryName: "changelog", source: SkillSource(repo: "Example/Skills", path: "changelog"))
    private let mine = Skill(name: "pdf", directoryName: "pdf")

    private var installed: [Skill] { [packPdf, packDocx, changelog, mine] }

    @Test
    func skillsGroupByPackThenCollection() {
        let (groups, loose) = SkillScope.grouped(installed)
        #expect(groups.map(\.entry) == [.pack(Self.pack), .collection("Example/Skills")])
        #expect(groups[0].skills.map(\.id) == [packPdf.id, packDocx.id])
        #expect(loose.map(\.id) == [mine.id])
    }

    @Test
    func tickingAGroupListsItAndDropsEntriesItCovers() {
        let names = SkillScope.setGroup(
            .pack(Self.pack), members: [packPdf, packDocx], allowed: true,
            in: ["docx", "Changelog", "user/pdf"], installed: installed)
        #expect(names == ["Changelog", "user/pdf", "pack:\(Self.pack)"])
        #expect(SkillScope.tick(for: .pack(Self.pack), members: [packPdf, packDocx], in: names) == .on)

        // A pack skill added later is covered by the group entry.
        let later = Skill(name: "xlsx", directoryName: "xlsx", pluginId: Self.pack)
        var agent = AgentManager.newCustomAgentRecord(name: "Scoped")
        agent.skillNames = names
        #expect(agent.allowsSkill(later))
        #expect(!agent.allowsSkill(Skill(name: "other", directoryName: "other")))
    }

    @Test
    func groupTickReadsMixedFromItsMembers() {
        let members = [packPdf, packDocx]
        #expect(SkillScope.tick(for: .pack(Self.pack), members: members, in: []) == .off)
        #expect(SkillScope.tick(for: .pack(Self.pack), members: members, in: ["docx"]) == .mixed)
        #expect(SkillScope.tick(for: .pack(Self.pack), members: members, in: ["docx", "docs/pdf-2"]) == .on)
    }

    @Test
    func untickingAGroupMemberKeepsTheRest() {
        let names = SkillScope.setSkill(packDocx, allowed: false, in: ["pack:\(Self.pack)", "Changelog"], installed: installed)
        #expect(names == ["Changelog", "docs/pdf-2"])
        var agent = AgentManager.newCustomAgentRecord(name: "Scoped")
        agent.skillNames = names
        #expect(agent.allowsSkill(packPdf))
        #expect(!agent.allowsSkill(packDocx))
        #expect(!agent.allowsSkill(mine))
    }

    @Test
    func untickingAGroupRemovesItsMembersOnly() {
        let names = SkillScope.setGroup(
            .pack(Self.pack), members: [packPdf, packDocx], allowed: false,
            in: ["docx", "docs/pdf-2", "user/pdf", "Changelog"], installed: installed)
        #expect(names == ["user/pdf", "Changelog"])
    }

    @Test
    func tickingASharedNameUsesTheExactName() {
        #expect(SkillScope.setSkill(mine, allowed: true, in: [], installed: installed) == ["user/pdf"])
        #expect(SkillScope.setSkill(changelog, allowed: true, in: [], installed: installed) == ["Changelog"])
    }

    @Test
    func limitingStartsFromEveryInstalledSkill() {
        let names = SkillScope.everyInstalledEntry(installed)
        #expect(names == ["pack:\(Self.pack)", "collection:Example/Skills", "user/pdf"])
        var agent = AgentManager.newCustomAgentRecord(name: "Scoped")
        agent.skillNames = names
        #expect(installed.allSatisfy { agent.allowsSkill($0) })
    }
}
