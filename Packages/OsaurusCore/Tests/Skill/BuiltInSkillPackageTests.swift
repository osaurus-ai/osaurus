//
//  BuiltInSkillPackageTests.swift
//  osaurusTests
//
//  Built-in skills ship as bundled SKILL.md packages. Their ids and slugs
//  are stable, and every tool they declare is a real tool name.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct BuiltInSkillPackageTests {
    /// Tools from the osaurus.xlsx and osaurus.pptx plugins, which Document
    /// Builder teaches and Osaurus does not register itself.
    private static let pluginToolNames: Set<String> = [
        "create_xlsx", "write_cells", "csv_to_xlsx", "read_xlsx", "save_xlsx",
        "create_presentation", "add_slide", "add_text", "save_presentation",
    ]

    @Test
    func everyPackageLoadsWithItsFixedIdentity() throws {
        let skills = Skill.builtInSkills
        #expect(
            skills.compactMap(\.directoryName) == [
                "autonomous-scheduler", "content-summarizer", "data-keeper", "data-visualizer",
                "document-builder", "mac-automator", "personal-organizer", "web-researcher",
                "workspace-assistant",
            ])
        #expect(Set(skills.map(\.id)).count == skills.count)
        for skill in skills {
            #expect(skill.isBuiltIn)
            #expect(skill.id.uuidString.hasPrefix("00000001-0000-0000-0000-"))
            #expect(!skill.description.isEmpty)
            #expect(!skill.keywords.isEmpty)
            #expect(!skill.instructions.hasPrefix("---"))
            #expect(skill.author == "Osaurus")
        }
        let researcher = try #require(skills.first { $0.directoryName == "web-researcher" })
        #expect(researcher.id == UUID(uuidString: "00000001-0000-0000-0000-000000000008"))
        #expect(researcher.name == L("Web Researcher"))
    }

    @Test
    func declaredToolsAreRealToolNames() {
        // Folder and git tools register only while a folder is mounted.
        let folderTools = (FolderToolFactory.buildCoreTools() + FolderToolFactory.buildGitTools()).map(\.name)
        let known = ToolRegistry.shared.builtInToolNames
            .union(folderTools)
            .union(AppleApp.allCases.flatMap(\.toolNames))
            .union(Self.pluginToolNames)
        for skill in Skill.builtInSkills {
            let declared = skill.allowedTools ?? []
            let registered = Set(ToolRegistry.shared.specs(forTools: declared).map(\.function.name))
            #expect(!declared.isEmpty, "\(skill.directoryName ?? skill.name) declares no tools")
            for name in declared {
                #expect(
                    known.contains(name) || registered.contains(name),
                    "\(skill.directoryName ?? skill.name): unknown tool \(name)")
                #expect(skill.instructions.contains("`\(name)`"), "\(name) is declared but never taught")
            }
            for name in skill.toolsLoadedWithSkill {
                #expect(declared.contains(name))
            }
        }
    }

    @Test
    func onlyDataVisualizerBringsATool() {
        let loading = Skill.builtInSkills.filter { !$0.toolsLoadedWithSkill.isEmpty }
        #expect(loading.map(\.directoryName) == ["data-visualizer"])
        #expect(loading.first?.toolsLoadedWithSkill == ["render_chart"])
        // A user copy of a built-in does not inherit the automatic load.
        #expect(loading.first?.importedCopy().toolsLoadedWithSkill == [])
    }
}
