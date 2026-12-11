//
//  AgentCreatorLauncher.swift
//  osaurus
//
//  Opens a New Agent chat: a Configurator chat with an empty draft bound
//  to it, in a tab of the main window's Chat. An intro asks what the agent
//  should do, then the agent takes shape beside the conversation; only its
//  Create button saves anything.
//

import Foundation

@MainActor
enum AgentCreatorLauncher {
    enum Source: String {
        case agentsPage = "agents_page"
        case sidebar
        case lesson
    }

    /// Opens New Agent in the window the person is in (else a new one),
    /// continuing the draft in progress unless a `brief` asks for a fresh
    /// one. The brief is sent first when a model can answer.
    static func open(brief: String? = nil, source: Source = .agentsPage) {
        let brief = brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if brief.isEmpty, let draft = resumableDraft {
            resume(draft)
            return
        }
        let manager = ChatWindowManager.shared
        guard let state = manager.currentOrNewWindowState() else { return }
        state.showAgentCreation {
            state.newTab(agentId: Agent.configuratorId, startsConversation: false)
            start(in: state.session)
        }
        manager.showWindow(id: state.windowId)
        if !brief.isEmpty, state.session.hasAnyModel || state.session.isDiscoveringModels {
            state.session.send(brief)
        }
        FeatureTelemetry.agentCreationStarted(source: source.rawValue)
    }

    /// Opens New Agent on `draft`: its tab when one is open, else its saved
    /// chat, else a new chat on the draft.
    static func resume(_ draft: AgentDraft) {
        let manager = ChatWindowManager.shared
        let sessionId = draft.sessionID.flatMap(UUID.init(uuidString:))
        if let sessionId, let windowId = manager.revealOpenSession(sessionId, showImmediately: false),
            let state = manager.windowState(id: windowId)
        {
            state.showAgentCreation { _ = state.focusTab(forSessionId: sessionId) }
            manager.showWindow(id: windowId)
            return
        }
        guard let state = manager.currentOrNewWindowState() else { return }
        state.showAgentCreation {
            if let sessionId,
                let saved = ChatSessionsManager.shared.session(for: sessionId) ?? ChatSessionStore.load(id: sessionId)
            {
                state.openSessionInNewTab(saved)
                return
            }
            // The chat was never saved: open on the draft with a new opening.
            state.newTab(agentId: Agent.configuratorId, startsConversation: false)
            let id = sessionId ?? UUID()
            if draft.sessionID == nil { AgentDraftStore.shared.bind(draft.id, to: id.uuidString) }
            state.session.sessionId = id
            state.session.createdAt = Date()
            start(in: state.session)
            retitle(sessionId: id, name: draft.agent.name)
        }
        manager.showWindow(id: state.windowId)
    }

    /// The draft New Agent continues: one whose chat is open (in the
    /// person's window first), else the newest one left with something in it.
    static var resumableDraft: AgentDraft? {
        openDrafts.first ?? AgentDraftStore.shared.unfinishedDrafts.first
    }

    private static var openDrafts: [AgentDraft] {
        let manager = ChatWindowManager.shared
        let focused = manager.focusedWindowState
        let windows = (focused.map { [$0] } ?? []) + manager.allWindowStates.filter { $0 !== focused }
        return windows.flatMap(\.tabs).compactMap { tab in
            guard tab.session.agentId == Agent.configuratorId,
                let draft = AgentDraftStore.shared.draft(forSession: tab.session.sessionId?.uuidString),
                !draft.isCreated
            else { return nil }
            return draft
        }
    }

    /// Drops `draft` and closes its chat wherever it is open, `window`
    /// included.
    static func discard(_ draft: AgentDraft, from window: ChatWindowState? = nil) {
        var closed = false
        if let sessionId = draft.sessionID.flatMap(UUID.init(uuidString:)) {
            var windows = ChatWindowManager.shared.allWindowStates
            if let window, !windows.contains(where: { $0 === window }) { windows.append(window) }
            for state in windows {
                closed = state.closeAgentCreation(sessionId: sessionId) || closed
            }
        }
        AgentDraftStore.shared.delete(draft.id)
        // A closed tab already counted it (`noteClosed`).
        if !closed { FeatureTelemetry.agentCreationAbandoned(touchedFields: draft.touched.count) }
    }

    /// Binds a fresh draft to `session`.
    static func start(in session: ChatSession) {
        if session.sessionId == nil {
            session.sessionId = UUID()
            session.createdAt = Date()
        }
        guard let sessionID = session.sessionId?.uuidString else { return }
        if AgentDraftStore.shared.draft(forSession: sessionID) == nil {
            AgentDraftStore.shared.create(sessionID: sessionID)
        }
        session.title = L("New Agent")
    }

    /// Titles the creation chat after the draft ("New agent: Trip
    /// Planner"). The next turn's save persists it.
    static func retitle(sessionId: UUID?, name: String) {
        guard let sessionId else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name.isEmpty ? L("New Agent") : L("New agent: \(name)")
        for session in ChatWindowManager.shared.sessions(forSessionId: sessionId) where session.title != title {
            session.title = title
        }
    }

    /// Titles the creation chat after the agent it made and saves it.
    static func noteCreated(_ agent: Agent, sessionId: UUID?) {
        retitle(sessionId: sessionId, name: agent.name)
        guard let sessionId else { return }
        for session in ChatWindowManager.shared.sessions(forSessionId: sessionId) { session.save() }
    }

    /// A closed New Agent tab whose draft was never created.
    static func noteClosed(_ session: ChatSession) {
        guard session.agentId == Agent.configuratorId,
            let draft = AgentDraftStore.shared.draft(forSession: session.sessionId?.uuidString), !draft.isCreated
        else { return }
        FeatureTelemetry.agentCreationAbandoned(touchedFields: draft.touched.count)
    }

    /// A New Agent chat going away before anything was said or drafted
    /// takes its empty draft with it.
    static func dropEmptyDraft(of session: ChatSession) {
        guard session.agentId == Agent.configuratorId, session.turns.isEmpty, !session.isStreaming,
            let draft = AgentDraftStore.shared.draft(forSession: session.sessionId?.uuidString),
            !draft.isCreated, draft.isEmpty
        else { return }
        AgentDraftStore.shared.delete(draft.id)
    }
}
