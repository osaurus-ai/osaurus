//
//  AgentModeConversationsTests.swift
//  osaurusTests
//
//  Agent mode is off until the user turns it on, each mode lists only its
//  own conversations, and turning agent mode off again brings the window
//  back as it was.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct AgentModeConversationsTests {
    /// Runs with a configuration of its own and empty chat storage.
    private func run(_ body: @MainActor () async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-mode-\(UUID().uuidString)")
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
            try await body()
        }
    }

    private func store(_ title: String, agentId: UUID = Agent.defaultId, at date: Date = Date()) -> ChatSessionData {
        let data = ChatSessionData(
            id: UUID(), title: title, createdAt: date, updatedAt: date,
            turns: [ChatTurnData(role: .user, content: "\(title) question")], agentId: agentId)
        ChatSessionStore.save(data)
        ChatSessionsManager.shared.refresh()
        return data
    }

    private var listed: Set<UUID> { Set(ChatSessionsManager.shared.sessions.map(\.id)) }

    // MARK: The flag

    @Test func agentModeIsOffByDefault() throws {
        #expect(DefaultAgentConfiguration().orchestratorMode == .router)
        #expect(DefaultAgentConfiguration.default.agentModeConversations == nil)
        for json in ["{}", #"{"orchestratorMode":"later"}"#] {
            let read = try JSONDecoder().decode(DefaultAgentConfiguration.self, from: Data(json.utf8))
            #expect(read.orchestratorMode == .router)
            #expect(read.agentModeConversations == nil)
        }
    }

    @Test func aConfigurationThatNeverHadAgentModeSaysNothingAboutIt() throws {
        let saved = try JSONEncoder().encode(DefaultAgentConfiguration(defaultModel: "any"))
        #expect(!String(decoding: saved, as: UTF8.self).contains("agentModeConversations"))
    }

    // MARK: Two buckets

    @Test func eachModeListsOnlyItsOwnConversations() async throws {
        try await run {
            let start = Date(timeIntervalSinceNow: -1000)
            let router = store("router", at: start)
            #expect(listed == [router.id])

            AgentManager.shared.setOrchestratorMode(.agent, at: start.addingTimeInterval(100))
            #expect(listed.isEmpty)
            let agent = store("agent", agentId: UUID(), at: start.addingTimeInterval(200))
            #expect(listed == [agent.id])

            AgentManager.shared.setOrchestratorMode(.router, at: start.addingTimeInterval(300))
            let later = store("later", at: start.addingTimeInterval(400))
            #expect(listed == [router.id, later.id])

            AgentManager.shared.setOrchestratorMode(.agent, at: start.addingTimeInterval(500))
            #expect(listed == [agent.id])
            #expect(ChatSessionStore.load(id: router.id)?.turns.count == 1)
            #expect(ChatSessionStore.load(id: later.id)?.turns.count == 1)
        }
    }

    @Test func aSaveInTheOtherModeStaysOutOfTheList() async throws {
        try await run {
            var router = store("router", at: Date(timeIntervalSinceNow: -100))
            AgentManager.shared.setOrchestratorMode(.agent)
            router.title = "renamed"
            router.updatedAt = Date()
            ChatSessionsManager.shared.saveAsync(router)
            #expect(listed.isEmpty)
        }
    }

    @Test func aChatAnotherMacRunsStaysWithRouterMode() {
        var conversations = AgentModeConversations()
        conversations.modeChanged(to: .agent, at: Date(timeIntervalSince1970: 0))
        #expect(conversations.contains(id: UUID(), createdAt: Date(), isElsewhere: false))
        #expect(!conversations.contains(id: UUID(), createdAt: Date(), isElsewhere: true))
    }

    @Test func theConversationKeepsItsIdentityAcrossSwitches() async throws {
        try await run {
            AgentManager.shared.setOrchestratorMode(.agent)
            let home = try #require(ChatWindowState.homeConversationId)
            AgentManager.shared.setOrchestratorMode(.router)
            #expect(ChatWindowState.homeConversationId == nil)
            AgentManager.shared.setOrchestratorMode(.agent)
            #expect(ChatWindowState.homeConversationId == home)
        }
    }

    // MARK: The window

    @Test func turningItOffBringsTheWindowBackAsItWas() async throws {
        try await run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            window.session.turns.append(ChatTurn(role: .user, content: "first"))
            window.newTab()
            window.session.turns.append(ChatTurn(role: .user, content: "second"))
            window.newTab()
            window.session.turns.append(ChatTurn(role: .user, content: "third"))
            window.selectTab(id: window.tabs[1].id)
            window.session.input = "not sent yet"
            let tabs = window.tabs.map(\.id)
            let sessions = window.tabs.map { ObjectIdentifier($0.session) }
            let active = window.activeTabId

            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AgentManager.shared.setOrchestratorMode(.agent)
                #expect(window.tabs.count == 1)
                #expect(window.session.sessionId == ChatWindowState.homeConversationId)
                #expect(window.session.turns.isEmpty)
                AgentManager.shared.setOrchestratorMode(.router)
            }

            #expect(window.tabs.map(\.id) == tabs)
            #expect(window.tabs.map { ObjectIdentifier($0.session) } == sessions)
            #expect(window.activeTabId == active)
            #expect(window.session.turns.map(\.content) == ["second"])
            #expect(window.session.input == "not sent yet")
        }
    }

    @Test func everyWayToANewChatLeadsToTheOneConversation() async throws {
        try await run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AgentManager.shared.setOrchestratorMode(.agent)
                let home = window.activeTabId
                window.session.turns.append(ChatTurn(role: .user, content: "hello"))
                window.startNewChat()
                window.newTab()
                window.startNewChat(with: Agent.defaultId)
                window.switchAgent(to: Agent.defaultId)
                #expect(window.tabs.map(\.id) == [home])
                #expect(window.session.turns.count == 1)
            }
        }
    }

    @Test func aSecondWindowShowsNoRouterChatAndComesBack() async throws {
        try await run {
            let first = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let second = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            first.session.turns.append(ChatTurn(role: .user, content: "first"))
            second.session.turns.append(ChatTurn(role: .user, content: "second"))
            ChatWindowManager.shared.withRegisteredWindowStateForTesting(first) {
                ChatWindowManager.shared.withRegisteredWindowStateForTesting(second) {
                    AgentManager.shared.setOrchestratorMode(.agent)
                    #expect([first, second].allSatisfy { $0.session.turns.isEmpty })
                    #expect([first, second].count { $0.isOnHomeConversation } == 1)
                    #expect([first, second].count { $0.isSetAside } == 1)
                    AgentManager.shared.setOrchestratorMode(.router)
                }
            }
            #expect(first.session.turns.map(\.content) == ["first"])
            #expect(second.session.turns.map(\.content) == ["second"])
            #expect(!first.isSetAside && !second.isSetAside)
        }
    }

    @Test func settingsStaysOpenWhenTheModeChanges() async throws {
        try await run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                window.mainSurface = .settings
                AgentManager.shared.setOrchestratorMode(.agent)
                #expect(window.mainSurface == .settings)
                window.mainSurface = .chat
                window.mainSurface = .settings
                AgentManager.shared.setOrchestratorMode(.router)
                #expect(window.mainSurface == .settings)
            }
        }
    }

    @Test func rememberedTabsComeBackBehindSettings() async throws {
        try await run {
            let saved = ChatSessionData(
                title: "Saved", turns: [ChatTurnData(from: ChatTurn(role: .user, content: "hello"))])
            ChatSessionStore.save(saved)
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            window.mainSurface = .settings
            let record = ChatTabLayoutRecord(
                tabs: [.init(sessionId: saved.id, lastActivatedAt: Date())], activeSessionId: saved.id, savedAt: Date())
            #expect(window.restoreTabs(from: record) == 1)
            #expect(window.session.sessionId == saved.id)
            #expect(window.mainSurface == .settings)
        }
    }

    @Test func theConversationIsNamedAfterTheAgent() async throws {
        try await run {
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AgentManager.shared.setOrchestratorMode(.agent)
                window.session.turns.append(ChatTurn(role: .user, content: "Plan a trip"))
                window.session.save()
                #expect(window.session.title == Agent.default.displayName)
                AgentManager.shared.setOrchestratorMode(.router)
            }
        }
    }

    // MARK: Folded topics

    @Test func aTopicCountsMessagesNotSteps() {
        let turns = [
            ChatTurn(role: .user, content: "question"), ChatTurn(role: .assistant, content: ""),
            ChatTurn(role: .tool, content: "result"), ChatTurn(role: .assistant, content: "one more look"),
            ChatTurn(role: .tool, content: "result"), ChatTurn(role: .assistant, content: "answer"),
        ]
        let fold = TopicFold(
            id: UUID(), number: 1, topicID: UUID(), title: "Trip", line: "", summary: "", decisions: [], openItems: [],
            references: [], coveredTurnIDs: turns.map(\.id), createdInPass: 1)
        let rows = FoldedTopicRows(turns: turns, folds: [fold], expandedIds: []).inserted(into: [])
        #expect(rows.first?.kind == .foldedTopic(title: "Trip", messages: 2))
    }

    @Test func aFoldedTopicIsOneRowUntilItIsOpened() {
        let turns = (0..<6).map { ChatTurn(role: $0 % 2 == 0 ? .user : .assistant, content: "turn \($0)") }
        let fold = TopicFold(
            id: UUID(), number: 1, topicID: UUID(), title: "Trip", line: "", summary: "", decisions: [], openItems: [],
            references: [], coveredTurnIDs: turns[0..<4].map(\.id), createdInPass: 1)
        func blocks(_ rows: FoldedTopicRows) -> [ContentBlock] {
            rows.inserted(
                into: BlockMemoizer().blocks(from: rows.turns, streamingTurnId: nil, agentName: "Osaurus"))
        }
        let closed = FoldedTopicRows(turns: turns, folds: [fold], expandedIds: [])
        #expect(closed.turns.map(\.id) == turns[4...].map(\.id))
        #expect(blocks(closed).first?.kind == .foldedTopic(title: "Trip", messages: 4))
        #expect(blocks(closed).count { $0.id == FoldedTopicRows.blockId(fold) } == 1)

        let open = FoldedTopicRows(turns: turns, folds: [fold], expandedIds: [FoldedTopicRows.blockId(fold)])
        #expect(open.turns.map(\.id) == turns.map(\.id))
        #expect(blocks(open).first?.id == FoldedTopicRows.blockId(fold))

        let none = FoldedTopicRows(turns: turns, folds: [], expandedIds: [])
        #expect(none.turns.map(\.id) == turns.map(\.id))
        #expect(blocks(none) == BlockMemoizer().blocks(from: turns, streamingTurnId: nil, agentName: "Osaurus"))
    }
}
