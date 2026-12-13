//
//  SkillProgressiveLoadTests.swift
//  osaurusTests
//
//  A skill load returns its instructions and a list of its files; each file
//  loads by `file/<skill>/<path>` through the same tool, within the agent's
//  skill scope.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SkillProgressiveLoadTests {

    @Test @MainActor
    func loadListsPackageFilesAsIds() async throws {
        try await SkillCatalogTests.withTempStorage {
            let skill = try await Self.makePackagedSkill()

            let result = try await CapabilitiesLoadTool().execute(
                argumentsJSON: #"{"ids": ["skill/\#(skill.name)"]}"#)

            #expect(result.contains("Fill the form using forms.md."))
            #expect(result.contains("## Files"))
            #expect(result.contains("file/\(skill.name)/forms.md"))
            #expect(result.contains("file/\(skill.name)/scripts/fill.py"))
            #expect(result.contains("script)"))
            // Small references still arrive inline, and are not listed twice.
            #expect(result.contains("Tiny reference."))
            #expect(!result.contains("file/\(skill.name)/references/tiny.md"))
            // The large reference is listed, not inlined.
            #expect(result.contains("file/\(skill.name)/references/large.md"))
            #expect(!result.contains(String(repeating: "y", count: 500)))
        }
    }

    @Test @MainActor
    func fileIdLoadsOneFile() async throws {
        try await SkillCatalogTests.withTempStorage {
            let skill = try await Self.makePackagedSkill()

            let result = try await CapabilitiesLoadTool().execute(
                argumentsJSON: #"{"ids": ["file/\#(skill.name)/forms.md"]}"#)
            #expect(result.contains("## File: forms.md"))
            #expect(result.contains("Field one goes first."))

            let nested = try await CapabilitiesLoadTool().execute(
                argumentsJSON: #"{"ids": ["file/\#(skill.name)/scripts/fill.py"]}"#)
            #expect(nested.contains("print('filled')"))
        }
    }

    @Test @MainActor
    func fileIdRefusesEscapesAndMissingFiles() async throws {
        try await SkillCatalogTests.withTempStorage {
            let skill = try await Self.makePackagedSkill()
            let secret = OsaurusPaths.skills().appendingPathComponent("secret.txt")
            try "do not read".write(to: secret, atomically: true, encoding: .utf8)

            let escape = try await CapabilitiesLoadTool().execute(
                argumentsJSON: #"{"ids": ["file/\#(skill.name)/../secret.txt"]}"#)
            #expect(!escape.contains("do not read"))

            let missing = try await CapabilitiesLoadTool().execute(
                argumentsJSON: #"{"ids": ["file/\#(skill.name)/nope.md"]}"#)
            #expect(missing.contains("has no file"))
        }
    }

    @Test @MainActor
    func fileIdRespectsTheAgentSkillList() async throws {
        try await SkillCatalogTests.withTempStorage {
            let skill = try await Self.makePackagedSkill()
            var agent = Agent(name: "Limited \(UUID().uuidString.prefix(6))", systemPrompt: "")
            agent.skillNames = ["some-other-skill"]
            AgentManager.shared.add(agent)

            let result = try await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                try await CapabilitiesLoadTool().execute(
                    argumentsJSON: #"{"ids": ["file/\#(skill.name)/forms.md"]}"#)
            }
            _ = await AgentManager.shared.delete(id: agent.id)
            #expect(!result.contains("Field one goes first."))
            #expect(result.contains("not enabled for this agent"))
        }
    }

    @Test @MainActor
    func loadSaysWhatTheAgentLacks() async throws {
        try await SkillCatalogTests.withTempStorage {
            let skill = try await Self.makePackagedSkill()
            var declared = skill
            declared.allowedTools = ["render_chart", "Bash(git:*)"]
            await SkillManager.shared.update(declared)

            let bare = ToolExecutionScope(exposed: [])
            let lacking = try await ChatExecutionContext.$toolExecutionScope.withValue(bare) {
                try await CapabilitiesLoadTool().execute(argumentsJSON: #"{"ids": ["skill/\#(skill.name)"]}"#)
            }
            #expect(lacking.contains("## What this skill needs"))
            #expect(lacking.contains("`render_chart`"))
            #expect(!lacking.contains("`Bash"))
            #expect(lacking.contains("ships scripts"))

            let shell = ToolExecutionScope(
                exposed: ["shell_run", "render_chart"].map {
                    Tool(type: "function", function: ToolFunction(name: $0, description: nil, parameters: nil))
                })
            let equipped = try await ChatExecutionContext.$toolExecutionScope.withValue(shell) {
                try await CapabilitiesLoadTool().execute(argumentsJSON: #"{"ids": ["skill/\#(skill.name)"]}"#)
            }
            #expect(!equipped.contains("## What this skill needs"))
        }
    }

    @Test
    func fileListWithoutIdsUsesRelativePaths() {
        let files = [SkillFile(name: "forms.md", relativePath: "forms.md", size: 2048)]
        let listed = SkillManager.fileListSection(files, ids: nil)
        #expect(listed.contains("- forms.md (2.0 KB)"))
        #expect(!listed.contains("file/"))
    }

    // MARK: - Fixture

    @MainActor
    static func makePackagedSkill() async throws -> Skill {
        let created = await SkillManager.shared.create(
            name: "form-filler-\(UUID().uuidString.prefix(6).lowercased())",
            description: "Fills forms",
            instructions: "Fill the form using forms.md."
        )
        let directory = SkillStore.skillDirectory(for: created)
        let fm = FileManager.default
        try fm.createDirectory(at: directory.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.appendingPathComponent("references"), withIntermediateDirectories: true)
        try "Field one goes first.".write(
            to: directory.appendingPathComponent("forms.md"), atomically: true, encoding: .utf8)
        try "print('filled')".write(
            to: directory.appendingPathComponent("scripts/fill.py"), atomically: true, encoding: .utf8)
        try "Tiny reference.".write(
            to: directory.appendingPathComponent("references/tiny.md"), atomically: true, encoding: .utf8)
        try String(repeating: "y", count: SkillManager.inlineReferenceBudget + 100).write(
            to: directory.appendingPathComponent("references/large.md"), atomically: true, encoding: .utf8)
        await SkillManager.shared.refresh()
        return try #require(SkillManager.shared.skill(for: created.id))
    }
}
