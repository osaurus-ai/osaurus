//
//  AgentCreatorPage.swift
//  osaurus
//
//  The main window's New Agent page: the Configurator chat with the agent
//  card beside it. The title bar's back button returns to wherever New
//  Agent was opened from.
//

import SwiftUI

/// The New Agent surface of a chat window. Create lands in a chat with the
/// new agent; Discard goes back.
struct AgentCreatorMainDestination: View {
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject private var creator = AgentCreatorController.shared

    var body: some View {
        Group {
            if let chat = creator.chat {
                AgentCreatorPage(
                    chat: chat, onDiscard: discard, onCreated: landOnCreatedAgent,
                    onShowsIntro: { showsIntro in
                        withAnimation(windowState.theme.motion.standard) { windowState.newAgentShowsIntro = showsIntro }
                    })
                    .id(ObjectIdentifier(chat))
            } else {
                Color.clear.onAppear(perform: leave)
            }
        }
        .background(windowState.theme.surface.canvas)
        .environment(\.theme, windowState.theme)
    }

    private func discard() {
        creator.discard()
        leave()
    }

    /// Chat with the new agent; showing it runs its first-run setup check.
    private func landOnCreatedAgent(_ agentId: UUID) {
        creator.finish()
        windowState.leaveNewAgent {
            windowState.showMainSurface(.chat)
            windowState.switchAgent(to: agentId)
        }
    }

    /// Nothing left to show: back where New Agent was opened from.
    private func leave() {
        guard windowState.mainSurface == .newAgent else { return }
        if !windowState.returnToPreviousSurface() {
            windowState.leaveNewAgent { windowState.showMainSurface(.chat) }
        }
    }
}

struct AgentCreatorPage: View {
    @ObservedObject var chat: ChatWindowState
    let onDiscard: () -> Void
    let onCreated: (UUID) -> Void
    /// Whether the intro is showing, for the window's sidebar.
    let onShowsIntro: (Bool) -> Void

    var body: some View {
        ChatView(windowState: chat, embedded: true, onAgentCreated: onCreated, onAgentDiscarded: onDiscard)
            .background { AgentCreatorIntroWatcher(chat: chat, session: chat.session, onChange: onShowsIntro) }
    }
}

/// Reports when the intro comes and goes: it follows the chat and its
/// draft, which the window around the page doesn't observe.
private struct AgentCreatorIntroWatcher: View {
    @ObservedObject var chat: ChatWindowState
    @ObservedObject var session: ChatSession
    @ObservedObject private var store = AgentDraftStore.shared
    let onChange: (Bool) -> Void

    var body: some View {
        Color.clear
            .onChange(of: chat.agentCreatorShowsIntro, initial: true) { _, showsIntro in onChange(showsIntro) }
    }
}
