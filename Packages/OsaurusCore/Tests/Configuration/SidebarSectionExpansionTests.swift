//
//  SidebarSectionExpansionTests.swift
//  osaurusTests
//
//  The Developer Tools switch turns off even while one of its tabs is
//  selected, and turning it off leaves that tab for the fallback.
//

import Testing

@testable import OsaurusCore

struct SidebarSectionExpansionTests {
    private let developers = ManagementSection.developers.rawValue
    private let developerItems = ["server", "sandbox", "tasks"]

    @Test func switchingOffWhileOnADeveloperTabTurnsOffAndLeavesTheTab() {
        let on = SidebarSectionExpansion.toggle(
            developers, itemIds: developerItems, in: [], selection: "agents", fallbackSelection: "agents")
        #expect(on.expanded == [developers])
        #expect(on.selection == nil)

        let off = SidebarSectionExpansion.toggle(
            developers, itemIds: developerItems, in: on.expanded, selection: "server",
            fallbackSelection: "agents")
        #expect(off.expanded.isEmpty)
        #expect(off.selection == "agents")
    }

    @Test func switchingOffWithAnUnrelatedTabSelectedKeepsTheSelection() {
        let off = SidebarSectionExpansion.toggle(
            developers, itemIds: developerItems, in: [developers, "other"], selection: "memory",
            fallbackSelection: "agents")
        #expect(off.expanded == ["other"])
        #expect(off.selection == nil)
    }

    @Test func switchingOnNeverMovesTheSelection() {
        let on = SidebarSectionExpansion.toggle(
            developers, itemIds: developerItems, in: [], selection: "server", fallbackSelection: "agents")
        #expect(on.expanded == [developers])
        #expect(on.selection == nil)
    }
}
