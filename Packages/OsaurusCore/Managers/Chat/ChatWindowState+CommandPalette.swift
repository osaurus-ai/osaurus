//
//  ChatWindowState+CommandPalette.swift
//  osaurus
//
//  The ⌘K command palette's hold on a chat window: opening and closing
//  it, the chats and commands it offers, and what picking one does. Every
//  pick goes through the same calls the sidebar, rail and menus use.
//

import AppKit
import Foundation

/// Who a chat is with, as the tab strip and the palette draw it.
struct ChatAgentBadge: Equatable {
    let name: String
    /// Seeds the badge's color, the same seed the sidebar uses.
    let colorSeed: String
    let mascotId: String?
    let customImageURL: URL?

    @MainActor
    static func of(_ scope: ChatTabScope) -> ChatAgentBadge {
        switch scope {
        case .local(let id):
            let agent =
                ChatWindowState.resolvedAgent(id, in: AgentManager.shared.agents)
                ?? AgentManager.shared.agent(for: id) ?? .default
            return ChatAgentBadge(
                name: agent.displayName,
                colorSeed: agent.name,
                mascotId: agent.avatar,
                customImageURL: agent.customAvatarURL
            )
        case .workspace(let address, let workspaceId):
            let shared = SharedAgentIdentity.resolve(
                address: address,
                workspaceId: workspaceId.isEmpty ? nil : workspaceId
            )
            return ChatAgentBadge(
                name: shared.name,
                colorSeed: shared.name,
                mascotId: shared.avatar,
                customImageURL: shared.customAvatarURL
            )
        case .hosted(let device, let agentId):
            let entry = SyncAgentDirectory.shared.entry(device: device, agentId: agentId)
            let name = entry?.name ?? L("Agent")
            return ChatAgentBadge(name: name, colorSeed: name, mascotId: entry?.avatar, customImageURL: nil)
        }
    }

    /// `ChatTabScope.of(_:)` for a saved chat. `me` is this Mac's sync key.
    static func scope(of data: ChatSessionData, me: String?) -> ChatTabScope {
        let host = data.hostDevice.flatMap { !$0.isEmpty && $0 != me ? $0 : nil }
        if let device = host ?? data.servedElsewhere(me: me), let agentId = data.agentId {
            return .hosted(device: device, agentId: agentId)
        }
        if let context = data.workspace, !context.isServedForTeammate {
            return .workspace(context.agentAddress.lowercased(), workspaceId: context.workspaceId)
        }
        return .local(data.agentId ?? Agent.defaultId)
    }
}

/// A command the palette offers.
struct CommandPaletteAction {
    let command: CommandPaletteModel.Command
    let symbol: String
    var shortcut: String? = nil
    let run: @MainActor () -> Void
}

extension ChatWindowState {

    // MARK: Presentation

    /// ⌘K. Refused while a dialog is up in this window.
    func toggleCommandPalette() {
        if isCommandPalettePresented {
            dismissCommandPalette()
        } else {
            showCommandPalette()
        }
    }

    func showCommandPalette() {
        guard !isCommandPalettePresented, ThemedAlertCenter.shared.active(for: .chat(windowId)) == nil else {
            return
        }
        commandPalettePresentation &+= 1
        isCommandPalettePresented = true
    }

    /// The palette hands focus back to whatever had it.
    func dismissCommandPalette() {
        guard isCommandPalettePresented else { return }
        isCommandPalettePresented = false
    }

    // MARK: Chats

    /// Every chat the palette can switch to: this window's tabs, then the
    /// saved chats All chats lists.
    func commandPaletteChats(
        saved: [ChatSessionData]
    ) -> (chats: [CommandPaletteModel.Chat], badges: [UUID: ChatAgentBadge]) {
        var cache: [ChatTabScope: ChatAgentBadge] = [:]
        func badge(_ scope: ChatTabScope) -> ChatAgentBadge {
            if let hit = cache[scope] { return hit }
            let made = ChatAgentBadge.of(scope)
            cache[scope] = made
            return made
        }

        let savedById = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let home = Self.homeConversationId
        var chats: [CommandPaletteModel.Chat] = []
        var badges: [UUID: ChatAgentBadge] = [:]

        for tab in tabs where Self.isStripTab(tab) {
            let live = tab.session
            let row = live.sessionId.flatMap { savedById[$0] }
            // Agent mode's one conversation is listed even while empty.
            let isHome = home != nil && live.sessionId == home
            let hasContent =
                isHome || row != nil || tab.isHibernated || !live.turns.isEmpty || live.isStreaming
                || live.awaitingClarify != nil || live.isHydratingTranscript
            guard hasContent else { continue }
            // A tab kept out of the strip is listed like any saved chat.
            if tab.isHiddenFromStrip, row?.archived ?? live.archived { continue }
            let id = live.sessionId ?? tab.id
            guard badges[id] == nil else { continue }
            let owner = badge(ChatTabScope.of(live))
            badges[id] = owner
            chats.append(
                CommandPaletteModel.Chat(
                    id: id,
                    title: isHome ? owner.name : Self.commandPaletteTitle(live.title),
                    agentName: owner.name,
                    updatedAt: max(live.updatedAt, row?.updatedAt ?? .distantPast),
                    isPinned: row?.pinned ?? live.pinned,
                    tabActivatedAt: tab.isHiddenFromStrip ? nil : tab.lastActivatedAt,
                    isCurrent: tab.id == activeTabId && showsConversation,
                    isNamedAfterAgent: isHome
                )
            )
        }

        let me = SyncService.shared.core?.deviceKey()
        for row in saved where badges[row.id] == nil {
            guard AllChatsModel.isListed(row), AllChatsModel.passes(row, filter: .all) else { continue }
            let scope = ChatAgentBadge.scope(of: row, me: me)
            // The Architect's chats open in Workflows.
            guard scope != .local(Agent.architectId) else { continue }
            let owner = badge(scope)
            badges[row.id] = owner
            chats.append(
                CommandPaletteModel.Chat(
                    id: row.id,
                    title: row.id == home ? owner.name : Self.commandPaletteTitle(row.title),
                    agentName: owner.name,
                    updatedAt: row.updatedAt,
                    isPinned: row.pinned,
                    isNamedAfterAgent: row.id == home
                )
            )
        }
        return (chats, badges)
    }

    private static func commandPaletteTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? LCached("New Chat") : trimmed
    }

    /// Switch to a chat picked in the palette: its tab when it has one,
    /// else a new tab, so the chat being left stays a click away.
    func openChatFromCommandPalette(id: UUID) {
        isCommandPalettePresented = false
        isCompactSidebarPresented = false
        if let tab = tabs.first(where: { $0.session.sessionId == id || $0.id == id }) {
            selectTab(id: tab.id)
        } else if let data = ChatSessionsManager.shared.session(for: id) {
            // A New Agent or Architect tab is never reused for a chat.
            if let activeTab, !Self.isStripTab(activeTab) { showChatBeforeAgentCreation() }
            openSessionInNewTab(data)
        } else {
            return
        }
        focusComposer()
    }

    func searchAllChatsFromCommandPalette(_ query: String) {
        isCommandPalettePresented = false
        if agentCreationHidesSidebar { showChatBeforeAgentCreation() }
        showAllChats(AllChatsRequest(query: query))
    }

    // MARK: Commands

    func runCommandPaletteAction(_ action: CommandPaletteAction) {
        isCommandPalettePresented = false
        action.run()
    }

    func commandPaletteActions() -> [CommandPaletteAction] {
        let available = availableWindowShortcuts
        var actions: [CommandPaletteAction] = []

        func add(
            _ id: String,
            _ title: String,
            symbol: String,
            shortcut: AppShortcut? = nil,
            keywords: [String] = [],
            suggested: Bool = false,
            run: @escaping @MainActor (ChatWindowState) -> Void
        ) {
            actions.append(
                CommandPaletteAction(
                    command: .init(id: id, title: title, keywords: keywords, isSuggested: suggested),
                    symbol: symbol,
                    shortcut: shortcut?.displayString(),
                    run: { [weak self] in
                        guard let self else { return }
                        run(self)
                    }
                )
            )
        }

        func add(_ shortcut: AppShortcut, symbol: String, run: @escaping @MainActor (ChatWindowState) -> Void) {
            add(shortcut.rawValue, shortcut.title, symbol: symbol, shortcut: shortcut, run: run)
        }

        let offersNewChat = self.offersNewChat
        if offersNewChat {
            add("newChat", AppShortcut.newChat.title, symbol: AppMenuSymbol.newChat, shortcut: .newChat, suggested: true) {
                $0.showMainSurface(.chat)
                $0.newTabInCurrentProject()
                $0.focusComposer()
            }
            add(.newTab, symbol: AppMenuSymbol.newTab) {
                $0.showMainSurface(.chat)
                $0.openNewTab()
                $0.focusComposer()
            }
        }
        add("allChats", L("All chats"), symbol: "clock", keywords: ["history"], suggested: true) {
            $0.searchAllChatsFromCommandPalette("")
        }

        let destinations: [(MainSurface, String, String, [String])] = [
            (.home, L("Spaces"), "square.grid.2x2", ["home"]),
            (.chat, L("Chat"), "message", []),
            (.workflows, L("Workflows"), "point.forward.to.point.capsulepath", []),
            (.insights, L("Insights"), "chart.bar.doc.horizontal", []),
            (.settings, L("Settings"), AppMenuSymbol.settings, ["preferences"]),
            (.help, L("Help"), AppMenuSymbol.help, []),
        ]
        for (surface, title, symbol, keywords) in destinations where surface != mainSurface {
            add(
                "go.\(surface.rawValue)",
                title,
                symbol: symbol,
                shortcut: surface == .settings ? .settings : nil,
                keywords: keywords + ["go to"],
                suggested: surface != .help
            ) { state in
                if surface == .help { state.showMainSurface(.help) } else { state.showMainSurfaceFromRail(surface) }
            }
        }

        if available.contains(.reopenClosedTab) {
            add(.reopenClosedTab, symbol: AppMenuSymbol.reopenClosedTab) { $0.reopenLastClosedTab() }
        }
        if showsTabStrip, showsConversation, !isOnLoneHomeTab {
            add("closeTab", L("Close Tab"), symbol: "xmark") { $0.closeStripTab(id: $0.activeTabId) }
        }
        if available.contains(.find) {
            add(.find, symbol: AppMenuSymbol.find) { $0.showFindBar() }
        }
        if available.contains(.toggleSidebar) {
            add(.toggleSidebar, symbol: AppMenuSymbol.toggleSidebar) { state in
                if state.mainSurface == .settings {
                    state.isSettingsSidebarCollapsed.toggle()
                } else {
                    state.toggleSidebar()
                }
            }
        }
        if available.contains(.toggleContextPanel) {
            add(.toggleContextPanel, symbol: AppMenuSymbol.toggleContextPanel) { $0.toggleContextPanel() }
        }
        if available.contains(.stopGenerating) {
            add(.stopGenerating, symbol: AppMenuSymbol.stopGenerating) { $0.stopActiveRun() }
        }
        add(.newWorkflow, symbol: AppMenuSymbol.workflows) { $0.showNewWorkflow() }
        // Agent mode has one window.
        if offersNewChat {
            add(.newWindow, symbol: AppMenuSymbol.newWindow) {
                ChatWindowManager.shared.createWindow(agentId: $0.agentId)
            }
        }
        add(.keyboardShortcuts, symbol: AppMenuSymbol.keyboardShortcuts) { _ in
            AppDelegate.shared?.showKeyboardShortcuts()
        }

        for agent in agents where offersNewChat && agent.id != Agent.architectId && !Agent.isHiddenBuiltIn(agent.id) {
            let id = agent.id
            add("agent.\(id.uuidString)", L("New chat with \(agent.displayName)"), symbol: AppMenuSymbol.agent) {
                $0.showMainSurface(.chat)
                $0.startNewChat(with: id)
                $0.focusComposer()
            }
        }
        return actions
    }
}
