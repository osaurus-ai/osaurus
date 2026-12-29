//
//  ChatWindowState+AgentMode.swift
//  osaurus
//
//  A window in agent mode shows the Orchestrator's one conversation. Its
//  router tabs are set aside, still live, and come back as they were when
//  the user turns agent mode off; the same the other way around.
//

import Foundation
import SwiftUI

/// One mode's tabs in a window that shows the other mode.
struct ModeTabs {
    let tabs: [ChatTab]
    let activeTabId: UUID
    let surface: ChatWindowState.MainSurface
    let isSetAside: Bool
}

extension ChatWindowState {
    /// The Orchestrator's conversation in agent mode; nil in router mode.
    static var homeConversationId: UUID? {
        let configuration = DefaultAgentConfigurationStore.load()
        guard configuration.orchestratorMode == .agent else { return nil }
        return configuration.agentModeConversations?.home
    }

    /// The chat on screen is the Orchestrator's conversation. It belongs to
    /// no project.
    var isOnHomeConversation: Bool {
        guard let home = Self.homeConversationId else { return false }
        return session.sessionId == home
    }

    /// In agent mode, shows the Orchestrator's conversation instead of
    /// starting another. False in router mode and for every other agent.
    func showHomeConversation(for agentId: UUID) -> Bool {
        guard agentId == Agent.defaultId, let home = Self.homeConversationId else { return false }
        if isOnHomeConversation {
            showConversation()
            return true
        }
        if focusTab(forSessionId: home) { return true }
        if ChatWindowManager.shared.revealOpenSession(home, excludingWindowId: windowId) != nil { return true }
        isSetAside = false
        openHomeTab(home)
        return true
    }
}
