//
//  ChatWindowStateSettingsSurfaceTests.swift
//  osaurusTests
//
//  Settings is a destination of the chat window, beside Chat and
//  Workflows: opening it lands on the requested page without touching the
//  window's chat tabs, back never leaves it, and a compact window
//  collapses its sidebar to icons until the window widens again.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatWindowStateSettingsSurfaceTests {

    private static func withSelectedTabRestored(_ body: () throws -> Void) rethrows {
        let manager = ManagementStateManager.shared
        let original = manager.selectedTab
        defer { manager.selectedTab = original }
        try body()
    }

    @Test("showSettings lands on the requested page and keeps the chat tab")
    func showSettingsSelectsTab() async throws {
        try await ChatHistoryTestStorage.run {
            Self.withSelectedTabRestored {
                let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                defer { window.cleanup() }
                let chatTab = window.activeTabId

                window.showSettings(tab: .models)
                #expect(window.mainSurface == .settings)
                #expect(ManagementStateManager.shared.selectedTab == .models)
                #expect(window.activeTabId == chatTab)

                window.showSettings()
                #expect(ManagementStateManager.shared.selectedTab == .models, "no tab keeps the page on screen")

                #expect(window.goBack() == false, "back never leaves Settings")
                #expect(window.mainSurface == .settings)

                window.showMainSurface(.chat)
                #expect(window.mainSurface == .chat)
                #expect(window.activeTabId == chatTab)
            }
        }
    }

    @Test("Insights is its own page surface and leaves Settings' page alone")
    func insightsIsItsOwnSurface() async throws {
        try await ChatHistoryTestStorage.run {
            Self.withSelectedTabRestored {
                let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                defer { window.cleanup() }
                let chatTab = window.activeTabId

                window.showSettings(tab: .privacy)
                window.showMainSurface(.insights)
                #expect(window.mainSurface == .insights)
                #expect(window.showsPageSurface)
                #expect(ManagementStateManager.shared.selectedTab == .privacy, "Settings keeps its page")
                #expect(window.activeTabId == chatTab)
                #expect(window.goBack() == false, "back never leaves Insights")

                window.showMainSurface(.chat)
                #expect(window.showsPageSurface == false)
                #expect(window.activeTabId == chatTab)
            }
        }
    }

    @Test("Help is a page of the window, opened from the rail, and keeps the chat tab")
    func helpIsItsOwnSurface() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let chatTab = window.activeTabId

            window.showMainSurfaceFromRail(.help)
            #expect(window.mainSurface == .help)
            #expect(window.showsPageSurface, "Cmd+F and Esc belong to Help, not the hidden chat")
            #expect(window.surfaceBack == nil, "the rail is top level")
            #expect(window.goBack() == false, "back never leaves Help")
            #expect(window.activeTabId == chatTab)

            window.showMainSurface(.insights)
            #expect(window.surfaceBack?.title == "Help")
            #expect(window.returnToPreviousSurface())
            #expect(window.mainSurface == .help)

            window.showMainSurfaceFromRail(.chat)
            #expect(window.showsPageSurface == false)
            #expect(window.activeTabId == chatTab)
        }
    }

    @Test("the toolbar's Help offers the way back, and clicked again goes back")
    func toolbarHelpOffersBack() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            let chatTab = window.activeTabId

            window.toggleHelp()
            #expect(window.mainSurface == .help)
            #expect(window.surfaceBack?.surface == .chat)
            #expect(window.surfaceBack?.title == "Chat")

            window.toggleHelp()
            #expect(window.mainSurface == .chat)
            #expect(window.activeTabId == chatTab)
            #expect(window.surfaceBack == nil)

            window.showMainSurfaceFromRail(.help)
            window.toggleHelp()
            #expect(window.mainSurface == .chat, "Help opened elsewhere closes to Chat")
        }
    }

    @Test("a link to another surface offers the way back, one jump at a time")
    func linkedSurfaceOffersBack() async throws {
        try await ChatHistoryTestStorage.run {
            Self.withSelectedTabRestored {
                let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                defer { window.cleanup() }
                let chatTab = window.activeTabId
                #expect(window.surfaceBack == nil)

                window.showSettings(tab: .privacy)
                window.showMainSurface(.insights)
                #expect(window.surfaceBack?.surface == .settings)
                #expect(window.surfaceBack?.title == ManagementTab.privacy.label)

                #expect(window.returnToPreviousSurface())
                #expect(window.mainSurface == .settings)
                #expect(ManagementStateManager.shared.selectedTab == .privacy)
                #expect(window.surfaceBack?.surface == .chat)

                #expect(window.returnToPreviousSurface())
                #expect(window.mainSurface == .chat)
                #expect(window.activeTabId == chatTab)
                #expect(window.surfaceBack == nil)
                #expect(window.returnToPreviousSurface() == false)
            }
        }
    }

    /// What `AgentCreatorLauncher.open` does in a window, without a model.
    private static func openAgentCreation(in window: ChatWindowState) {
        window.showAgentCreation {
            window.newTab(agentId: Agent.configuratorId, startsConversation: false)
            AgentCreatorLauncher.start(in: window.session)
        }
    }

    private static func draft(in window: ChatWindowState) -> AgentDraft? {
        AgentDraftStore.shared.draft(forSession: window.session.sessionId?.uuidString)
    }

    @Test("New Agent is a tab of Chat that waits there while the person goes back to the chat before it")
    func newAgentIsAChatTab() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.session.sessionId = UUID()
            let chatTab = window.activeTabId

            Self.openAgentCreation(in: window)
            let creationTab = window.activeTabId
            #expect(window.mainSurface == .chat)
            #expect(window.isOnAgentCreation)
            #expect(window.showsPageSurface == false)
            #expect(window.surfaceBack == nil, "opened from Chat: back is the title bar's ‹ Chat")
            #expect(creationTab != chatTab)
            #expect(window.agentCreatorShowsIntro)
            #expect(window.agentCreationHidesSidebar == false, "the intro keeps the chat sidebar")

            window.agentCreatorFillingIn = true
            #expect(window.agentCreationHidesSidebar, "the agent card takes the sidebar's place")

            window.leaveAgentCreation()
            #expect(window.activeTabId == chatTab)
            #expect(window.isOnAgentCreation == false)
            #expect(window.agentCreatorFillingIn == false, "filling in belongs to the New Agent chat")
            #expect(window.tabs.contains { $0.id == creationTab })

            window.selectTab(id: creationTab)
            #expect(window.isOnAgentCreation)
            #expect(window.agentCreatorFillingIn)
            let draft = try #require(Self.draft(in: window))

            window.discardAgentCreation()
            #expect(window.tabs.contains { $0.id == creationTab } == false)
            #expect(window.activeTabId == chatTab, "closing New Agent lands on the chat before it")
            #expect(AgentDraftStore.shared.draft(id: draft.id) == nil)
        }
    }

    @Test("New Agent opened from Settings goes back there, and Create keeps that way back")
    func newAgentFromSettingsKeepsItsBack() async throws {
        try await ChatHistoryTestStorage.run {
            try Self.withSelectedTabRestored {
                let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                defer { window.cleanup() }

                window.showSettings(tab: .agents)
                Self.openAgentCreation(in: window)
                let creationTab = window.activeTabId
                #expect(window.isOnAgentCreation)
                #expect(window.surfaceBack?.surface == .settings)

                window.leaveAgentCreation()
                #expect(window.mainSurface == .settings)
                #expect(ManagementStateManager.shared.selectedTab == .agents)
                #expect(window.tabs.contains { $0.id == creationTab }, "the New Agent chat waits in its tab")

                window.showAgentCreation { window.selectTab(id: creationTab) }
                #expect(window.isOnAgentCreation)
                #expect(window.surfaceBack?.surface == .settings)
                let draft = try #require(Self.draft(in: window))
                AgentDraftStore.shared.markCreated(draft.id, agentId: Agent.defaultId)

                window.finishAgentCreation(createdAgentId: Agent.defaultId)
                #expect(window.isOnAgentCreation == false)
                #expect(window.mainSurface == .chat)
                #expect(window.agentId == Agent.defaultId)
                #expect(window.tabs.contains { $0.id == creationTab } == false)
                #expect(window.surfaceBack?.surface == .settings, "back skips the closed New Agent chat")
                #expect(AgentDraftStore.shared.draft(id: draft.id) == nil)
            }
        }
    }

    @Test("closing a lone New Agent chat opens a chat rather than another New Agent")
    func closingLoneNewAgentOpensAChat() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }

            Self.openAgentCreation(in: window)
            #expect(window.tabs.count == 1, "the blank chat gave way to New Agent")
            let draft = try #require(Self.draft(in: window))

            window.closeTab(id: window.activeTabId)
            #expect(window.tabs.count == 1)
            #expect(window.agentId == Agent.defaultId)
            #expect(window.isOnAgentCreation == false)
            #expect(AgentDraftStore.shared.draft(id: draft.id) == nil, "an empty draft goes with its chat")
        }
    }

    @Test("the navigation rail is top level and drops the way back")
    func railDropsBack() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }

            window.showMainSurface(.insights)
            #expect(window.surfaceBack != nil)
            window.showMainSurfaceFromRail(.settings)
            #expect(window.surfaceBack == nil)
            window.showMainSurfaceFromRail(.insights)
            #expect(window.surfaceBack == nil)
        }
    }

    @Test("a Workflows page a link opened goes back to the link after its own pages")
    func workflowsLinkBackAfterOwnPages() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.showMainSurfaceFromRail(.insights)

            let workflowID = UUID()
            window.showWorkflowRun(workflowID: workflowID, runID: UUID())
            #expect(window.surfaceBack?.surface == .insights)

            window.pushWorkflowsPage(.workflow(workflowID))
            #expect(window.surfaceBack == nil, "Workflows' own back button steps out first")
            #expect(window.goBack())
            #expect(window.surfaceBack?.surface == .insights)

            #expect(window.goBack())
            #expect(window.mainSurface == .insights)
            #expect(window.surfaceBack == nil)
        }
    }

    @Test("a compact window collapses the Settings sidebar and widening restores the choice")
    func compactCollapsesSidebar() async throws {
        try await ChatHistoryTestStorage.run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.updateShellBreakpoint(.wide)

            #expect(window.isSettingsSidebarCollapsed == false)
            window.updateShellBreakpoint(.compact)
            #expect(window.isSettingsSidebarCollapsed)
            window.updateShellBreakpoint(.regular)
            #expect(window.isSettingsSidebarCollapsed == false)

            window.isSettingsSidebarCollapsed = true
            window.updateShellBreakpoint(.compact)
            window.isSettingsSidebarCollapsed = false
            window.updateShellBreakpoint(.wide)
            #expect(window.isSettingsSidebarCollapsed, "widening restores the choice from before compact")
        }
    }
}
