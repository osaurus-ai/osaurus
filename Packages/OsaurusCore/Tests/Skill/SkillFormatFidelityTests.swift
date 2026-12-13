//
//  SkillFormatFidelityTests.swift
//  OsaurusCoreTests
//
//  A SKILL.md that enters the library must come back out with everything
//  its author wrote: the spec fields Osaurus models (`license`,
//  `compatibility`, `allowed-tools`), where the skill was added from, and
//  any frontmatter or metadata Osaurus does not model. Saving used to
//  rewrite the file from five fields and drop the rest.
//

import Foundation
import Testing

@testable import OsaurusCore

struct SkillFormatFidelityTests {

    private static let publicSkill = """
        ---
        name: pdf-tools
        description: Fill, merge and split PDF files.
        license: Apache-2.0
        compatibility: Requires Python 3.11 and network access
        allowed-tools: Bash(python3:*) Read Write
        argument-hint: "[file]"
        model: inherit
        hooks:
          pre: ./scripts/check.sh
        metadata:
          author: Example Co
          version: "2.1.0"
          homepage: https://example.com/pdf
        ---

        Use the scripts in scripts/ to edit PDFs.
        """

    @Test
    func specFieldsParse() throws {
        let skill = try Skill.parseAgentSkillsFormat(from: Self.publicSkill)
        #expect(skill.license == "Apache-2.0")
        #expect(skill.compatibility == "Requires Python 3.11 and network access")
        #expect(skill.allowedTools == ["Bash(python3:*)", "Read", "Write"])
        #expect(skill.author == "Example Co")
        #expect(skill.version == "2.1.0")
        #expect(skill.extraMetadata == ["homepage": "https://example.com/pdf"])
    }

    @Test
    func unknownFrontmatterSurvivesARoundTrip() throws {
        let skill = try Skill.parseAgentSkillsFormat(from: Self.publicSkill)
        let written = skill.toAgentSkillsFormatWithId()
        #expect(written.contains("argument-hint: \"[file]\""))
        #expect(written.contains("model: inherit"))
        #expect(written.contains("hooks:\n  pre: ./scripts/check.sh"))
        #expect(written.contains("license: Apache-2.0"))
        #expect(written.contains("homepage: \"https://example.com/pdf\""))

        let reparsed = try Skill.parseAgentSkillsFormat(from: written)
        #expect(reparsed.license == skill.license)
        #expect(reparsed.compatibility == skill.compatibility)
        #expect(reparsed.allowedTools == skill.allowedTools)
        #expect(reparsed.extraFrontmatter == skill.extraFrontmatter)
        #expect(reparsed.extraMetadata == skill.extraMetadata)
        #expect(reparsed.id == skill.id)
        // A second save writes the same bytes: nothing accumulates.
        #expect(reparsed.toAgentSkillsFormatWithId() == written)
    }

    @Test
    func sourceRoundTrips() throws {
        var skill = try Skill.parseAgentSkillsFormat(from: Self.publicSkill)
        skill.source = SkillSource(repo: "example/skills", path: "skills/pdf-tools", commit: "abc123")
        let reparsed = try Skill.parseAgentSkillsFormat(from: skill.toAgentSkillsFormat())
        #expect(reparsed.source == skill.source)
        #expect(reparsed.source?.owner == "example")
        #expect(reparsed.extraMetadata?["osaurus-source"] == nil)
    }

    @Test
    func allowedToolsAcceptsEveryWildForm() {
        #expect(Skill.parseAllowedTools("Read Grep  Glob") == ["Read", "Grep", "Glob"])
        #expect(
            Skill.parseAllowedTools("Bash(git add:*), Bash(git status:*), Read")
                == ["Bash(git add:*)", "Bash(git status:*)", "Read"])
        #expect(Skill.parseAllowedTools("[Read, Write]") == ["Read", "Write"])
        #expect(Skill.parseAllowedTools(["Bash(git status:*)", " Read "]) == ["Bash(git status:*)", "Read"])
        #expect(Skill.parseAllowedTools("") == nil)
        #expect(Skill.parseAllowedTools(nil) == nil)
    }

    @Test
    func allowedToolsWithSpacesWriteAsAList() throws {
        let markdown = """
            ---
            name: git-helper
            description: Git chores.
            allowed-tools:
              - Bash(git status:*)
              - Read
            ---

            Body.
            """
        let skill = try Skill.parseAgentSkillsFormat(from: markdown)
        #expect(skill.allowedTools == ["Bash(git status:*)", "Read"])
        let written = skill.toAgentSkillsFormat()
        #expect(written.contains("allowed-tools:\n  - \"Bash(git status:*)\"\n  - Read"))
        #expect(try Skill.parseAgentSkillsFormat(from: written).allowedTools == skill.allowedTools)
    }

    @Test
    func blockListKeywordsParse() throws {
        let topLevel = """
            ---
            name: lister
            description: Lists.
            keywords:
              - alpha
              - beta
            ---

            Body.
            """
        #expect(try Skill.parseAgentSkillsFormat(from: topLevel).keywords == ["alpha", "beta"])

        let nested = """
            ---
            name: lister
            description: Lists.
            metadata:
              keywords:
                - gamma
                - delta
              author: Someone
            ---

            Body.
            """
        let skill = try Skill.parseAgentSkillsFormat(from: nested)
        #expect(skill.keywords == ["gamma", "delta"])
        #expect(skill.author == "Someone")

        let flow = """
            ---
            name: lister
            description: Lists.
            keywords: [one, "two"]
            ---

            Body.
            """
        #expect(try Skill.parseAgentSkillsFormat(from: flow).keywords == ["one", "two"])
    }

    @Test
    func blockListsDoNotDisturbExistingYamlShapes() {
        let parsed = Skill.parseYamlBlock([
            "name: x",
            "tools:",
            "- Read",
            "- Bash(ls:*)",
            "metadata:",
            "  a: \"1\"",
            "description: >",
            "  folded",
            "  text",
            "empty:",
        ])
        #expect(parsed["tools"] as? [String] == ["Read", "Bash(ls:*)"])
        #expect((parsed["metadata"] as? [String: Any])?["a"] as? String == "1")
        #expect(parsed["description"] as? String == "folded text")
        #expect(parsed["empty"] == nil)
    }

    @Test
    func claudeMarkdownFlattensListsToCommaText() {
        let (frontmatter, _) = ClaudeMarkdownParser.extract(
            """
            ---
            name: reviewer
            tools:
              - Read
              - Grep
            ---
            Body
            """)
        #expect(frontmatter["tools"] == "Read, Grep")
    }

    @Test
    func importedCopyKeepsEveryDeclaredField() throws {
        var parsed = try Skill.parseAgentSkillsFormat(from: Self.publicSkill)
        parsed.keywords = ["pdf"]
        let copy = parsed.importedCopy(pluginId: "github:example/skills/pdf")
        #expect(copy.id != parsed.id)
        #expect(!copy.isBuiltIn)
        #expect(copy.keywords == ["pdf"])
        #expect(copy.license == parsed.license)
        #expect(copy.allowedTools == parsed.allowedTools)
        #expect(copy.extraFrontmatter == parsed.extraFrontmatter)
        #expect(copy.extraMetadata == parsed.extraMetadata)
        #expect(copy.pluginId == "github:example/skills/pdf")
    }

    @Test
    func olderJSONExportsStillDecode() throws {
        let legacy = """
            {"version":1,"skill":{"id":"\(UUID().uuidString)","name":"Old","description":"d",
            "version":"1.0.0","keywords":[],"instructions":"i","isBuiltIn":false,
            "createdAt":"2025-01-01T00:00:00Z","updatedAt":"2025-01-01T00:00:00Z",
            "references":[],"assets":[]}}
            """
        let skill = try Skill.importFromJSON(Data(legacy.utf8))
        #expect(skill.name == "Old")
        #expect(skill.license == nil)
        #expect(skill.allowedTools == nil)
    }
}
