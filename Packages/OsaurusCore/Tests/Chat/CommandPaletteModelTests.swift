//
//  CommandPaletteModelTests.swift
//  OsaurusCoreTests
//
//  The ⌘K palette's pure rules: what it suggests, how it ranks matches,
//  how the highlight moves and which keys it takes; and the tab strip's
//  sizing and ordering.
//

import Foundation
import Testing

@testable import OsaurusCore

struct CommandPaletteModelTests {
    private typealias Model = CommandPaletteModel

    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    private func chat(
        _ title: String,
        agent: String = "Orchestrator",
        at seconds: Double = 0,
        pinned: Bool = false,
        tab: Double? = nil,
        current: Bool = false
    ) -> Model.Chat {
        Model.Chat(
            id: UUID(),
            title: title,
            agentName: agent,
            updatedAt: date(seconds),
            isPinned: pinned,
            tabActivatedAt: tab.map(date),
            isCurrent: current
        )
    }

    private func titles(_ sections: [Model.Section], _ kind: Model.SectionKind) -> [String] {
        (sections.first { $0.kind == kind }?.items ?? []).map {
            switch $0 {
            case .chat(let chat): chat.title
            case .command(let command): command.title
            case .searchAllChats(let query): query
            }
        }
    }

    // MARK: Suggestions

    @Test func emptyQueryLeadsWithThePreviousTab() {
        let chats = [
            chat("Older tab", tab: 10), chat("Previous tab", tab: 20), chat("On screen", tab: 30, current: true),
            chat("Old", at: 1), chat("New", at: 2),
        ]
        let commands = [
            Model.Command(id: "a", title: "New Chat", isSuggested: true),
            Model.Command(id: "b", title: "Toggle Sidebar"),
        ]
        let sections = Model.sections(chats: chats, commands: commands, query: "  ")
        #expect(sections.map(\.kind) == [.tabs, .recent, .commands])
        #expect(titles(sections, .tabs) == ["Previous tab", "Older tab"])
        #expect(titles(sections, .recent) == ["New", "Old"])
        #expect(titles(sections, .commands) == ["New Chat"])
    }

    @Test func suggestionsAreCapped() {
        let chats = (0 ..< 30).map { chat("Chat \($0)", at: Double($0)) }
        let sections = Model.sections(chats: chats, commands: [], query: "")
        #expect(titles(sections, .recent).count == Model.recentLimit)
        #expect(titles(sections, .recent).first == "Chat 29")
    }

    // MARK: Matching

    @Test func betterMatchesScoreHigher() throws {
        let exact = try #require(Model.score("plan", in: "Plan"))
        let prefix = try #require(Model.score("plan", in: "Planning trip"))
        let word = try #require(Model.score("plan", in: "Trip planning"))
        let inside = try #require(Model.score("plan", in: "Explanations"))
        let initials = try #require(Model.score("tp", in: "Trip planning"))
        let abbreviation = try #require(Model.score("pln", in: "Trip planning"))
        #expect(exact > prefix && prefix > word && word > inside && inside > initials && initials > abbreviation)
    }

    @Test func matchingIgnoresCaseAccentsAndWordOrder() {
        #expect(Model.score("cafe", in: "Café menu") != nil)
        #expect(Model.score("trip PLAN", in: "Plan the trip") != nil)
        #expect(Model.score("xyz", in: "Plan the trip") == nil)
        #expect(Model.score("", in: "Plan") == nil)
        #expect(Model.score("aez", in: "a long sentence that wanders on and on until z") == nil)
    }

    @Test func titlesOutrankAgentNames() {
        let chats = [chat("Groceries", agent: "Coder", at: 9), chat("Coder setup", at: 1)]
        let sections = Model.sections(chats: chats, commands: [], query: "coder")
        #expect(titles(sections, .chats) == ["Coder setup", "Groceries"])
        #expect(titles(Model.sections(chats: chats, commands: [], query: "groc coder"), .chats) == ["Groceries"])
    }

    @Test func tiesGoToOpenThenPinnedThenNewest() {
        let chats = [
            chat("Note old", at: 1), chat("Note new", at: 5), chat("Note pinned", at: 2, pinned: true),
            chat("Note open", at: 0, tab: 1),
        ]
        let sections = Model.sections(chats: chats, commands: [], query: "note")
        #expect(titles(sections, .chats) == ["Note open", "Note pinned", "Note new", "Note old"])
    }

    @Test func theBetterSectionLeads() {
        let chats = [chat("Resetting expectations")]
        let commands = [Model.Command(id: "s", title: "Settings", keywords: ["preferences"])]
        #expect(Model.sections(chats: chats, commands: commands, query: "sett").first?.kind == .commands)
        #expect(
            Model.sections(chats: [chat("Settings ideas")], commands: commands, query: "sett").first?.kind == .chats
        )
        #expect(titles(Model.sections(chats: [], commands: commands, query: "pref"), .commands) == ["Settings"])
    }

    @Test func messageMatchesFollowWithoutRepeats() {
        let titled = chat("Invoice draft")
        let body = chat("March notes")
        let sections = Model.sections(
            chats: [titled, body],
            commands: [],
            query: " invoice ",
            messageMatches: [titled.id, body.id]
        )
        #expect(sections.map(\.kind) == [.chats, .messages, .more])
        #expect(titles(sections, .messages) == ["March notes"])
        #expect(sections.last?.items == [.searchAllChats("invoice")])
        #expect(!Model.searchesMessages(" a "))
        #expect(Model.searchesMessages("ab"))
    }

    @Test func messageMatchesComeAheadOfTrailingCommands() {
        let titled = chat("Newsletter intro")
        let bodies = (0 ..< 10).map { chat("Notes \($0)", at: Double($0)) }
        let matches = Set(bodies.map(\.id))
        let commands = [Model.Command(id: "n", title: "New Chat")]

        let sections = Model.sections(
            chats: [titled] + bodies, commands: commands, query: "new", messageMatches: matches)
        #expect(sections.map(\.kind) == [.chats, .messages, .commands, .more])
        #expect(titles(sections, .messages).count == Model.messageLimitAheadOfCommands)
        #expect(titles(sections, .messages).first == "Notes 9")
        let before = Model.sections(chats: [titled] + bodies, commands: commands, query: "new")
        #expect(before.first == sections.first, "late matches leave the leading row alone")

        let alone = Model.sections(chats: [titled] + bodies, commands: [], query: "new", messageMatches: matches)
        #expect(titles(alone, .messages).count == Model.messageLimit)
    }

    @Test func aNamedCommandStaysAheadOfMessageMatches() {
        let body = chat("March notes")
        let commands = [Model.Command(id: "s", title: "Settings")]
        let sections = Model.sections(chats: [body], commands: commands, query: "sett", messageMatches: [body.id])
        #expect(sections.map(\.kind) == [.commands, .messages, .more])
        let mixed = Model.sections(
            chats: [body, chat("Resetting plans")], commands: commands, query: "sett", messageMatches: [body.id])
        #expect(mixed.map(\.kind) == [.commands, .chats, .messages, .more])
        #expect(!Model.awaitsMessages(chats: [body], commands: commands, query: "sett"))

        let alias = [Model.Command(id: "h", title: "Spaces", keywords: ["home"])]
        let named = Model.sections(chats: [body], commands: alias, query: "Home", messageMatches: [body.id])
        #expect(named.map(\.kind) == [.commands, .messages, .more])
    }

    @Test func messageMatchesComeAheadOfLooselyMatchedCommands() {
        let body = chat("March notes", agent: "Writer")
        let commands = [
            Model.Command(id: "h", title: "Spaces", keywords: ["go to"]),
            Model.Command(id: "c", title: "Close Tab"),
        ]
        // A keyword, the middle of a word, and an abbreviation.
        for query in ["to", "lose", "clse"] {
            let before = Model.sections(chats: [body], commands: commands, query: query)
            #expect(before.map(\.kind) == [.commands, .more], "\(query)")
            #expect(Model.awaitsMessages(chats: [body], commands: commands, query: query), "\(query)")
            let after = Model.sections(chats: [body], commands: commands, query: query, messageMatches: [body.id])
            #expect(after.map(\.kind) == [.messages, .commands, .more], "\(query)")
        }
        let mixed = Model.sections(
            chats: [body, chat("Notes", agent: "Loser")], commands: commands, query: "lose",
            messageMatches: [body.id])
        #expect(mixed.map(\.kind) == [.chats, .messages, .commands, .more])
        #expect(!Model.awaitsMessages(chats: [body], commands: commands, query: "march"))
        #expect(!Model.awaitsMessages(chats: [body], commands: commands, query: ""))
    }

    @Test func noMatchStillOffersAllChats() {
        let sections = Model.sections(chats: [chat("Budget")], commands: [], query: "zebra")
        #expect(sections.map(\.kind) == [.more])
    }

    // MARK: Highlight

    @Test func highlightMovesAndStopsAtTheEnds() {
        let items: [Model.Item] = ["a", "b", "c"].map { .command(Model.Command(id: $0, title: $0)) }
        let ids = items.map(\.id)
        #expect(Model.highlighted(nil, in: items) == ids[0])
        #expect(Model.highlighted(ids[1], in: items) == ids[1])
        #expect(Model.highlighted("gone", in: items) == ids[0])
        #expect(Model.moved(ids[0], by: 1, in: items) == ids[1])
        #expect(Model.moved(ids[1], by: -1, in: items) == ids[0])
        #expect(Model.moved(ids[0], by: -1, in: items) == ids[0])
        #expect(Model.moved(ids[0], by: 8, in: items) == ids[2])
        #expect(Model.moved(nil, by: 1, in: []) == nil)
    }

    // MARK: Keys

    @Test func keysDriveThePalette() {
        #expect(CommandPaletteKey.action(keyCode: 125) == .move(1))
        #expect(CommandPaletteKey.action(keyCode: 126) == .move(-1))
        #expect(CommandPaletteKey.action(keyCode: 48) == .move(1))
        #expect(CommandPaletteKey.action(keyCode: 48, shift: true) == .move(-1))
        #expect(CommandPaletteKey.action(keyCode: 36) == .open)
        #expect(CommandPaletteKey.action(keyCode: 76) == .open)
        #expect(CommandPaletteKey.action(keyCode: 53) == .dismiss)
    }

    @Test func otherKeysStayWithTheFieldOrInputMethod() {
        #expect(CommandPaletteKey.action(keyCode: 0) == nil)
        #expect(CommandPaletteKey.action(keyCode: 48, control: true) == nil, "⌃⇥ still switches tabs")
        #expect(CommandPaletteKey.action(keyCode: 36, isComposing: true) == nil)
        #expect(CommandPaletteKey.action(keyCode: 53, isComposing: true) == nil)
        #expect(CommandPaletteKey.action(keyCode: 36, isRepeat: true) == .ignore)
        #expect(CommandPaletteKey.action(keyCode: 36, command: true) == .ignore)
        #expect(CommandPaletteKey.action(keyCode: 53, isRepeat: true) == .ignore)
    }

    // MARK: Tab strip

    @Test func tabsShareTheStripWithinLimits() {
        #expect(ChatTabStripLayout.tabWidth(count: 1, budget: 900, gap: 4) == ChatTabStripLayout.maxTabWidth)
        #expect(ChatTabStripLayout.tabWidth(count: 4, budget: 612, gap: 4) == 150)
        #expect(ChatTabStripLayout.tabWidth(count: 1, budget: 10, gap: 4) == ChatTabStripLayout.minTabWidth)
    }

    @Test func extraTabsFoldAway() {
        #expect(ChatTabStripLayout.capacity(count: 0, budget: 500, gap: 4, overflowReserve: 40) == 0)
        #expect(ChatTabStripLayout.capacity(count: 3, budget: 500, gap: 4, overflowReserve: 40) == 3)
        let shown = ChatTabStripLayout.capacity(count: 10, budget: 500, gap: 4, overflowReserve: 40)
        #expect(shown == 4)
        let width = ChatTabStripLayout.tabWidth(count: shown, budget: 460, gap: 4)
        #expect(width >= ChatTabStripLayout.overflowTabWidth)
        #expect(width * Double(shown) + 4 * Double(shown - 1) <= 460)
        #expect(ChatTabStripLayout.capacity(count: 5, budget: 20, gap: 4, overflowReserve: 40) == 1)
    }

    @Test func stripOrderWrapsAndPicksANeighbor() {
        #expect(ChatTabStripLayout.adjacentIndex(from: 2, offset: 1, count: 3) == 0)
        #expect(ChatTabStripLayout.adjacentIndex(from: 0, offset: -1, count: 3) == 2)
        #expect(ChatTabStripLayout.adjacentIndex(from: 0, offset: 1, count: 1) == nil)
        #expect(ChatTabStripLayout.neighborIndex(closing: 0, count: 3) == 1)
        #expect(ChatTabStripLayout.neighborIndex(closing: 2, count: 3) == 1)
        #expect(ChatTabStripLayout.neighborIndex(closing: 0, count: 1) == nil)
    }
}
