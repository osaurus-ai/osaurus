//
//  ChatTabStripNavigationTests.swift
//  OsaurusCoreTests
//
//  What the tab strip and the ⌘K palette do to a chat window: one strip
//  across agents, closing hands over to the neighbor, and a pick in the
//  palette lands on that chat from any destination.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatTabStripNavigationTests {

    private func makeAgent() -> Agent {
        let agent = Agent(name: "Strip-\(UUID().uuidString.prefix(6))")
        AgentManager.shared.add(agent)
        return agent
    }

    private func fill(_ window: ChatWindowState, _ text: String) -> UUID {
        window.session.turns.append(ChatTurn(role: .user, content: text))
        return window.activeTabId
    }

    private func stored(_ title: String) -> ChatSessionData {
        let data = ChatSessionData(
            id: UUID(),
            title: title,
            turns: [ChatTurnData(role: .user, content: "\(title) question")],
            agentId: Agent.defaultId
        )
        ChatSessionsManager.shared.save(data)
        return data
    }

    // MARK: Strip

    @Test func stripSpansAgents_andClosingPicksTheNeighbor() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = makeAgent()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }
            defer { window.cleanup() }

            let first = fill(window, "first")
            #expect(!window.availableWindowShortcuts.contains(.showNextTab))
            window.newTab(agentId: agent.id)
            let second = fill(window, "second")
            window.newTab(agentId: Agent.defaultId)
            let third = fill(window, "third")
            #expect(window.stripTabs.map(\.id) == [first, second, third])
            #expect(window.availableWindowShortcuts.contains(.showNextTab))

            window.selectTab(atStripIndex: 1)
            #expect(window.activeTabId == second)
            #expect(window.closeActiveTabIfPossible())
            #expect(window.activeTabId == third)
            #expect(window.activeScope == .local(Agent.defaultId))

            window.moveStripTab(id: third, to: 0)
            #expect(window.stripTabs.map(\.id) == [third, first])
        }
    }

    @Test func closingABlankTabBesideAnotherAgentsTabGoesThere() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = makeAgent()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }
            defer { window.cleanup() }

            let first = fill(window, "first")
            window.newTab(agentId: agent.id)
            #expect(window.closeActiveTabIfPossible(), "another agent's tab is still open")
            #expect(window.activeTabId == first)
            #expect(window.tabs.count == 1)
        }
    }

    @Test func closeOthersKeepsTheChosenTab() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let first = fill(window, "first")
            window.openNewTab()
            _ = fill(window, "second")
            window.openNewTab()
            _ = fill(window, "third")
            window.closeOtherStripTabs(keeping: first)
            #expect(window.tabs.map(\.id) == [first])
            #expect(window.activeTabId == first)
        }
    }

    @Test func stripShowsOnChatOnly_andNewTabLeavesAllChats() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            #expect(window.showsTabStrip)
            window.showAllChats()
            #expect(window.showsTabStrip)
            window.openNewTab()
            #expect(window.chatPage == .conversation)
            window.showMainSurface(.insights)
            #expect(!window.showsTabStrip)
        }
    }

    // MARK: Tabs kept out of the strip

    @Test func tabsRememberedBeforeTheStripStayOutUntilOpened() async throws {
        try await ChatHistoryTestStorage.run {
            let old = stored("Old")
            let reading = stored("Reading")
            defer {
                ChatSessionsManager.shared.delete(id: old.id)
                ChatSessionsManager.shared.delete(id: reading.id)
            }
            let legacy = ChatTabLayoutRecord(
                tabs: [
                    .init(sessionId: old.id, lastActivatedAt: Date(timeIntervalSince1970: 1)),
                    .init(sessionId: reading.id, lastActivatedAt: Date(timeIntervalSince1970: 2)),
                ],
                activeSessionId: reading.id,
                savedAt: Date()
            )
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }

            #expect(window.restoreTabs(from: legacy) == 2, "both tabs are still restored")
            await window.awaitTranscriptHydration()
            #expect(window.stripTabs.map(\.session.sessionId) == [reading.id])
            #expect(!window.availableWindowShortcuts.contains(.showNextTab))
            let listed = window.commandPaletteChats(saved: [old, reading]).chats
            #expect(listed.contains { $0.id == old.id && !$0.isOpen }, "found like any saved chat")

            // Still out after another relaunch.
            let saved = window.tabLayoutSnapshot()
            #expect(saved.tabs.map(\.shownInStrip) == [nil, true])
            let decoded = try JSONDecoder().decode(ChatTabLayoutRecord.self, from: JSONEncoder().encode(saved))
            #expect(decoded.tabs.map(\.shownInStrip) == [nil, true])

            window.openChatFromCommandPalette(id: old.id)
            window.focusTab(forSessionId: reading.id)
            await window.awaitTranscriptHydration()
            #expect(window.stripTabs.map(\.session.sessionId) == [old.id, reading.id])

            let next = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { next.cleanup() }
            #expect(next.restoreTabs(from: window.tabLayoutSnapshot()) == 2)
            #expect(next.stripTabs.map(\.session.sessionId) == [old.id, reading.id])
        }
    }

    @Test func closingTheLastShownTabNeverRevealsAHiddenOne() async throws {
        try await ChatHistoryTestStorage.run {
            let old = stored("Old")
            let shown = stored("Shown")
            defer {
                ChatSessionsManager.shared.delete(id: old.id)
                ChatSessionsManager.shared.delete(id: shown.id)
            }
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId, sessionData: shown)
            defer { window.cleanup() }
            let legacy = ChatTabLayoutRecord(
                tabs: [.init(sessionId: old.id, lastActivatedAt: Date())],
                activeSessionId: nil,
                savedAt: Date()
            )
            #expect(window.restoreTabs(from: legacy) == 1)

            #expect(window.closeActiveTabIfPossible())
            #expect(window.session.sessionId == nil, "a blank chat takes over")
            #expect(window.stripTabs.count == 1)
            #expect(window.tabs.contains { $0.session.sessionId == old.id && $0.isHiddenFromStrip })
            #expect(!window.closeActiveTabIfPossible(), "a lone blank tab falls through to the window")
        }
    }

    // MARK: Palette

    @Test func paletteOpensASavedChatInItsOwnTab() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let saved = stored("Palette target")
            defer { ChatSessionsManager.shared.delete(id: saved.id) }
            let before = fill(window, "working here")

            window.showMainSurface(.insights)
            #expect(window.availableWindowShortcuts.contains(.commandPalette))
            window.toggleCommandPalette()
            #expect(window.isCommandPalettePresented)

            let listed = window.commandPaletteChats(saved: [saved]).chats
            #expect(listed.contains { $0.id == saved.id && !$0.isOpen })
            #expect(listed.contains { $0.isOpen && !$0.isCurrent }, "a covered chat can be switched to")

            window.openChatFromCommandPalette(id: saved.id)
            #expect(!window.isCommandPalettePresented)
            #expect(window.mainSurface == .chat)
            #expect(window.session.sessionId == saved.id)
            #expect(window.tabs.count == 2)
            #expect(window.tabs.contains { $0.id == before })

            let opened = window.activeTabId
            window.selectTab(id: before)
            window.openChatFromCommandPalette(id: saved.id)
            #expect(window.activeTabId == opened, "an open chat is focused, not opened twice")
            #expect(window.tabs.count == 2)
        }
    }

    @Test func paletteReusesABlankTabFromAnotherDestination() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let saved = stored("From Insights")
            defer { ChatSessionsManager.shared.delete(id: saved.id) }
            window.showMainSurface(.insights)
            window.openChatFromCommandPalette(id: saved.id)
            #expect(window.mainSurface == .chat)
            #expect(window.session.sessionId == saved.id)
            #expect(window.tabs.count == 1)
        }
    }

    @Test func paletteLeavesOutArchivedAndBlankChats() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let archived = ChatSessionData(title: "Old", agentId: Agent.defaultId, archived: true)
            #expect(window.commandPaletteChats(saved: [archived]).chats.isEmpty)
        }
    }

    @Test func controllerFiltersMovesAndOpens() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let marker = "Zq\(UUID().uuidString.prefix(8))"
            let one = stored("\(marker) one")
            let two = stored("\(marker) two")
            defer {
                ChatSessionsManager.shared.delete(id: one.id)
                ChatSessionsManager.shared.delete(id: two.id)
            }

            window.showCommandPalette()
            let controller = CommandPaletteController()
            controller.start(in: window, window: nil)
            defer { controller.stop() }
            #expect(window.commandPalette === controller)

            controller.query = marker
            let items = controller.items
            #expect(items.count == 3, "two chats and the All chats search")
            #expect(controller.highlightedId == items.first?.id)
            controller.move(by: 1)
            #expect(controller.highlightedId == items[1].id)
            guard items.count == 3, case .chat(let chosen) = items[1] else {
                Issue.record("expected a chat")
                return
            }
            controller.openHighlighted()
            #expect(window.session.sessionId == chosen.id)
            #expect(!window.isCommandPalettePresented)
        }
    }

    @Test func earlyReturnWaitsForMessagesOverALooseCommand() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = makeAgent()
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { Task { _ = await AgentManager.shared.delete(id: agent.id) } }
            defer { window.cleanup() }
            // The middle of a word in "New chat with <agent>".
            let word = String(agent.name.suffix(5)).lowercased()
            let data = ChatSessionData(
                id: UUID(),
                title: "Unrelated title",
                turns: [ChatTurnData(role: .user, content: "about \(word) here")],
                agentId: Agent.defaultId
            )
            ChatSessionsManager.shared.save(data)
            defer { ChatSessionsManager.shared.delete(id: data.id) }
            for _ in 0 ..< 100 {
                if await ChatSessionStore.sessionIds(withContentContaining: word).contains(data.id) { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }

            window.showCommandPalette()
            let controller = CommandPaletteController()
            controller.start(in: window, window: nil)
            defer { controller.stop() }

            controller.query = word
            #expect(controller.sections.first?.kind == .commands)
            controller.openHighlighted()
            #expect(window.isCommandPalettePresented, "Return waits for the message search")
            for _ in 0 ..< 250 where window.isCommandPalettePresented {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(!window.isCommandPalettePresented)
            #expect(window.session.sessionId == data.id)
        }
    }

    @Test func commandsNavigate() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let actions = window.commandPaletteActions()
            #expect(Set(actions.map(\.command.id)).count == actions.count)
            #expect(!actions.contains { $0.command.id == "go.chat" }, "already on Chat")
            let insights = try #require(actions.first { $0.command.id == "go.insights" })
            window.showCommandPalette()
            window.runCommandPaletteAction(insights)
            #expect(window.mainSurface == .insights)
            #expect(!window.isCommandPalettePresented)

            window.searchAllChatsFromCommandPalette("budget")
            guard case .allChats(let request) = window.chatPage else {
                Issue.record("expected All chats")
                return
            }
            #expect(window.mainSurface == .chat)
            #expect(request.query == "budget")
        }
    }

    // MARK: Agent mode

    @Test func agentModeKeepsItsOneConversationAndRouterTabsComeBack() async throws {
        try await ChatHistoryTestStorage.run {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("strip-agent-mode-\(UUID().uuidString)")
            let previous = DefaultAgentConfigurationStore.overrideDirectory
            DefaultAgentConfigurationStore.overrideDirectory = directory
            DefaultAgentConfigurationStore.resetCacheForTests()
            defer {
                CapabilityIndexIdleRebuilder.shared.stop()
                DefaultAgentConfigurationStore.overrideDirectory = previous
                DefaultAgentConfigurationStore.resetCacheForTests()
                ChatSessionsManager.shared.refresh()
                try? FileManager.default.removeItem(at: directory)
            }
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let first = fill(window, "first")
            window.openNewTab()
            let second = fill(window, "second")
            window.moveStripTab(id: second, to: 0)
            window.openNewTab()
            _ = fill(window, "closed")
            window.session.save()
            window.closeStripTab(id: window.activeTabId)
            window.selectTab(id: second)
            #expect(window.availableWindowShortcuts.contains(.reopenClosedTab))
            @MainActor func newChatCommands() -> [String] {
                window.commandPaletteActions().map(\.command.id).filter {
                    $0 == "newChat" || $0 == AppShortcut.newTab.rawValue || $0.hasPrefix("agent.")
                }
            }
            #expect(window.offersNewChat)
            #expect(newChatCommands().contains("newChat"))

            try ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AgentManager.shared.setOrchestratorMode(.agent)
                let home = try #require(ChatWindowState.homeConversationId)
                #expect(window.stripTabs.map(\.session.sessionId) == [home])
                #expect(!window.offersNewChat)
                #expect(newChatCommands().isEmpty)
                let commands = window.commandPaletteActions().map(\.command.id)
                #expect(!commands.contains("closeTab"))
                #expect(!commands.contains(AppShortcut.newWindow.rawValue))
                #expect(!window.availableWindowShortcuts.contains(.reopenClosedTab))

                let found = window.commandPaletteChats(saved: ChatSessionsManager.shared.sessions)
                let listed = try #require(found.chats.first { $0.id == home }, "listed while still empty")
                #expect(listed.isNamedAfterAgent)
                #expect(listed.title == found.badges[home]?.name)
                #expect(found.chats.count == 1, "router chats stay out")

                let other = stored("other")
                window.openChatFromCommandPalette(id: other.id)
                #expect(window.stripTabs.map(\.session.sessionId) == [home, other.id])
                window.closeStripTab(id: window.activeTabId)
                #expect(window.isOnHomeConversation)

                _ = fill(window, "hello")
                #expect(!window.closeActiveTabIfPossible())
                #expect(window.isOnHomeConversation)
                window.showAllChats()
                window.openNewTab()
                #expect(window.chatPage == .conversation)
                #expect(window.stripTabs.map(\.session.sessionId) == [home])

                window.showMainSurface(.insights)
                window.openChatFromCommandPalette(id: home)
                #expect(window.mainSurface == .chat)
                #expect(window.isOnHomeConversation)

                AgentManager.shared.setOrchestratorMode(.router)
            }

            #expect(window.stripTabs.map(\.id) == [second, first])
            #expect(window.activeTabId == second)
            #expect(window.offersNewChat)
            #expect(newChatCommands().contains("newChat"))
            #expect(window.availableWindowShortcuts.contains(.reopenClosedTab))
        }
    }

    @Test func windowHoldsStillWhileThePointerIsOverTabs() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 400),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hold = TabStripWindowHoldView()
        var pointer = NSPoint(x: 500, y: 100)
        var buttonDown = false
        hold.pointerLocation = { _ in pointer }
        hold.isButtonDown = { buttonDown }
        hold.isEnabled = true
        hold.frame = NSRect(x: 100, y: 360, width: 300, height: 28)
        window.contentView?.addSubview(hold)
        func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            pointer = point
            hold.observe(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
        }
        let over = NSPoint(x: 200, y: 370)
        let away = NSPoint(x: 500, y: 100)
        #expect(window.isMovable)

        try send(.mouseMoved, over)
        #expect(!window.isMovable, "held before the press")
        buttonDown = true
        try send(.leftMouseDown, over)
        pointer = away
        hold.refresh()
        #expect(!window.isMovable, "held for the whole drag")
        buttonDown = false
        try send(.leftMouseUp, away)
        #expect(window.isMovable)

        buttonDown = true
        pointer = over
        hold.refresh()
        #expect(window.isMovable, "a press that began elsewhere keeps moving the window")
        buttonDown = false

        hold.refresh()
        #expect(!window.isMovable)
        hold.isEnabled = false
        hold.refresh()
        #expect(window.isMovable)
        hold.isEnabled = true
        hold.refresh()
        #expect(!window.isMovable)
        hold.removeFromSuperview()
        #expect(window.isMovable, "leaving the window lets go")
    }
}
