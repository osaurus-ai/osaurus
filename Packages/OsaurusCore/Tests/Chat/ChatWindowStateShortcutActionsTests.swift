//
//  ChatWindowStateShortcutActionsTests.swift
//  OsaurusCoreTests
//
//  What the menu shortcuts do to a chat window: ⌘1…⌘9 pick a tab of the
//  strip (⌘9 the last), Find Next opens a closed find bar before stepping,
//  ⌘F on Settings goes to Search Settings, and Stop is a no-op when idle.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatWindowStateShortcutActionsTests {

    @Test func selectTabAtScopedIndex_picksThatTab_andIgnoresOutOfRange() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.session.turns.append(ChatTurn(role: .user, content: "first"))
            window.newTab()
            window.session.turns.append(ChatTurn(role: .user, content: "second"))
            window.newTab()
            // A blank tab is dropped when you leave it.
            window.session.turns.append(ChatTurn(role: .user, content: "third"))
            let ids = window.scopedTabs.map(\.id)
            #expect(ids.count == 3)

            window.selectTab(atScopedIndex: 0)
            #expect(window.activeTabId == ids[0])
            window.selectTab(atScopedIndex: 2)
            #expect(window.activeTabId == ids[2])
            window.selectTab(atScopedIndex: 5)
            #expect(window.activeTabId == ids[2])
        }
    }

    @Test func findNext_opensAClosedBar_thenSteps() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            #expect(!window.isFindBarVisible)
            let focusBefore = window.findBarFocusRequestID

            window.stepFindMatch(by: 1)
            #expect(window.isFindBarVisible)
            #expect(window.findBarFocusRequestID != focusBefore)
            #expect(window.findStepRequest == nil)

            window.stepFindMatch(by: -1)
            let first = try #require(window.findStepRequest)
            #expect(first.delta == -1)
            window.stepFindMatch(by: -1)
            #expect(window.findStepRequest?.id != first.id, "repeating the same step still publishes")
        }
    }

    @Test func find_onSettings_focusesSearchSettings() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.showMainSurface(.settings)
            window.isSettingsSidebarCollapsed = false
            let before = window.settingsSearchFocusRequestID

            window.showFindBar()
            #expect(window.settingsSearchFocusRequestID != before)
            #expect(!window.isFindBarVisible)
        }
    }

    @Test func focusComposer_bumpsItsRequest() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let before = window.composerFocusRequestID
            window.focusComposer()
            #expect(window.composerFocusRequestID != before)
        }
    }

    @Test func stop_whenIdle_doesNothing() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            #expect(window.stopActiveRun() == false)
        }
    }
}
