//
//  ToolGlyphTests.swift
//  osaurusTests
//

import Testing

@testable import OsaurusCore

struct ToolGlyphTests {
    @Test func nameVerbPicksTheGlyph() {
        #expect(ToolGlyph.symbol(forToolName: "calendar_create_event") == "plus")
        #expect(ToolGlyph.symbol(forToolName: "calendar_delete_event") == "trash")
        #expect(ToolGlyph.symbol(forToolName: "calendar_update_event") == "pencil")
        #expect(ToolGlyph.symbol(forToolName: "calendar_list") == "list.bullet")
        #expect(ToolGlyph.symbol(forToolName: "calendar_open_event") == "arrow.up.forward.app")
        #expect(ToolGlyph.symbol(forToolName: "github.searchIssues") == "magnifyingglass")
    }

    @Test func nounOnlyNamesFallBackToTheDescriptionsLeadingVerb() {
        #expect(
            ToolGlyph.symbol(forToolName: "calendar_events", description: "List or search calendar events.")
                == "list.bullet")
        #expect(ToolGlyph.symbol(forToolName: "calendar_events", description: "Calendar events.") == ToolGlyph.fallback)
        #expect(ToolGlyph.symbol(forToolName: "") == ToolGlyph.fallback)
    }

    @Test func wordsSplitOnSeparatorsAndCamelCase() {
        #expect(ToolGlyph.words(in: "mcp__repo-createPullRequest") == ["mcp", "repo", "create", "pull", "request"])
    }
}
