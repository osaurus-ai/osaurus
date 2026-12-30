//
//  AgentModeSurfaceTests.swift
//  osaurusTests
//
//  The topics under the Orchestrator's row, the end of an open topic, the
//  mode menu and the context card. Set `AGENT_MODE_RENDER_DIR=/some/dir` to
//  also write each surface as a PNG for review.
//

import AppKit
import Foundation
import OsaurusSync
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct AgentModeSurfaceTests {
    private static func topic(_ title: String, covering turns: [ChatTurn] = [], isSaving: Bool? = nil) -> TopicFold {
        var fold = TopicFold(
            id: UUID(), number: 1, topicID: UUID(), title: title, line: "", summary: "", decisions: [], openItems: [],
            references: [], coveredTurnIDs: turns.map(\.id), createdInPass: 1)
        fold.isSaving = isSaving
        return fold
    }

    // MARK: Topics in the transcript

    @Test func anOpenTopicEndsWithARowThatClosesIt() throws {
        let turns = (0..<6).map { ChatTurn(role: $0 % 2 == 0 ? .user : .assistant, content: "turn \($0)") }
        let fold = Self.topic("Trip", covering: Array(turns[0..<4]))
        let id = FoldedTopicRows.blockId(fold)
        func blocks(_ expanded: Set<String>) -> [ContentBlock] {
            let rows = FoldedTopicRows(turns: turns, folds: [fold], expandedIds: expanded)
            return rows.inserted(into: BlockMemoizer().blocks(from: rows.turns, streamingTurnId: nil, agentName: "Osaurus"))
        }
        #expect(!blocks([]).contains { $0.kind == .topicEnd(topic: id) })

        let open = blocks([id])
        let end = try #require(open.firstIndex { $0.kind == .topicEnd(topic: id) })
        let covered = Set(fold.coveredTurnIDs)
        #expect(open[..<end].allSatisfy { covered.contains($0.turnId) })
        #expect(open[(end + 1)...].allSatisfy { !covered.contains($0.turnId) })
    }

    @Test func aTopicAtTheEndOfTheChatEndsTheTranscript() {
        let turns = (0..<2).map { ChatTurn(role: $0 == 0 ? .user : .assistant, content: "turn \($0)") }
        let fold = Self.topic("Trip", covering: turns)
        let id = FoldedTopicRows.blockId(fold)
        let rows = FoldedTopicRows(turns: turns, folds: [fold], expandedIds: [id])
        let blocks = rows.inserted(into: BlockMemoizer().blocks(from: rows.turns, streamingTurnId: nil, agentName: "Osaurus"))
        #expect(blocks.last?.kind == .topicEnd(topic: id))
    }

    /// The minimap and find list messages inside closed topics too.
    @Test func jumpingToAMessageInAClosedTopicOpensIt() async throws {
        try await AgentModeChat.run { window in
            try await ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                let session = window.session
                try await AgentModeChat.send(
                    ["My boat is named Peregrine.", "It is blue."], to: session, engine: ScriptedChatEngine())
                session.saveAsTopic()
                let message = try #require(AgentModeChat.userTurns(session).last)
                let topic = try #require(session.homeThread?.folds.first { $0.coveredTurnIDs.contains(message) })
                func isDrawn() -> Bool { session.visibleBlocks.contains { $0.id == "usermsg-\(message.uuidString)" } }
                session.rebuildVisibleBlocks()
                #expect(!isDrawn())

                session.revealTurn(message)
                #expect(session.expandedBlocksStore.isExpanded(FoldedTopicRows.blockId(topic)))
                #expect(isDrawn())
            }
        }
    }

    // MARK: Topics in the sidebar

    @Test func theSidebarListsTheNewestTopicsAndEveryOpenOrSavingOne() {
        var topics = (1...8).map { Self.topic("Topic \($0)") }
        topics[1].isSaving = true
        let listed = HomeSidebar.listed(topics, open: [topics[0].id], cap: 5)
        #expect(listed.map(\.title) == ["Topic 8", "Topic 7", "Topic 6", "Topic 5", "Topic 4", "Topic 2", "Topic 1"])
        #expect(HomeSidebar.listed(topics, open: [], cap: nil).count == 8)
    }

    // MARK: The mode menu

    @Test func theModeMenuIsOfferedOnlyAfterAgentModeWasTurnedOnInSettings() async throws {
        try await AgentModeChat.run(.router) { window in
            #expect(!OrchestratorModeSwitch.isOffered)
            OrchestratorModeSwitch.choose(.agent)
            #expect(OrchestratorModeSwitch.current == .router)

            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AgentManager.shared.setOrchestratorMode(.agent)
                AgentManager.shared.setOrchestratorMode(.router)
            }
            #expect(OrchestratorModeSwitch.isOffered)
        }
    }

    // MARK: Deleting the conversation

    @Test func deletingTheConversationInAllChatsTakesItsTopicsAndStartsAnEmptyOne() async throws {
        try await AgentModeChat.run { window in
            try await ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                let engine = ScriptedChatEngine()
                try await AgentModeChat.send(["My boat is named Peregrine."], to: window.session, engine: engine)
                window.session.saveAsTopic()
                let deleted = try #require(ChatWindowState.homeConversationId)
                #expect(HomeThread.topics(of: deleted).count == 1)
                #expect(ChatBatchActions.homeDeleteMessage([deleted]) != nil)

                ChatHistoryWindowActions(windowState: window, scope: .chat(window.windowId)).delete(deleted)

                let home = try #require(ChatWindowState.homeConversationId)
                #expect(home != deleted)
                #expect(window.session.sessionId == home && window.session.turns.isEmpty)
                #expect(HomeThread.topics(of: deleted).isEmpty && HomeThread.topics(of: home).isEmpty)
                #expect(!ChatSessionsManager.shared.sessions.contains { $0.id == deleted })
                #expect(ChatBatchActions.homeDeleteMessage([deleted]) == nil)

                try await AgentModeChat.send(["What is new?"], to: window.session, engine: engine)
                #expect(window.session.sessionId == home && window.session.homeThread?.conversation.id == home)
                #expect(ChatSessionStore.load(id: deleted) == nil)
                let last = try #require(await engine.requests.last)
                #expect(!last.messages.contains { ($0.content ?? "").contains("Peregrine") })
            }
        }
    }

    @Test func aDeletionFromAnotherDeviceClearsTheTopicsThoughTheChatWasNotLookedUp() async throws {
        try await AgentModeChat.run { window in
            try await ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                SyncInboundApplier.shared._resetForTesting()
                defer { SyncInboundApplier.shared._resetForTesting() }
                try await AgentModeChat.send(["My boat is named Peregrine."], to: window.session, engine: ScriptedChatEngine())
                window.session.saveAsTopic()
                let deleted = try #require(ChatWindowState.homeConversationId)
                let store = SyncConversationStore.shared
                #expect(!store.isMissing(deleted))
                let core = try SyncService.shared.open()
                let scope = try #require(store.scope(forSession: deleted))

                // Some other chat goes: the conversation stays.
                SyncInboundApplier.shared._receiveForTesting([.removed(scope: "unknown")])
                await SyncInboundApplier.shared._flushForTesting()
                #expect(ChatWindowState.homeConversationId == deleted && HomeThread.topics(of: deleted).count == 1)

                try? core.leaveConversation(scope: scope)
                store._resetForTesting()
                SyncInboundApplier.shared._receiveForTesting([.removed(scope: scope)])
                await SyncInboundApplier.shared._flushForTesting()
                #expect(ChatWindowState.homeConversationId != deleted)
                #expect(HomeThread.topics(of: deleted).isEmpty && window.session.turns.isEmpty)
            }
        }
    }

    // MARK: Renders

    @Test func theSurfacesDraw() async throws {
        for theme in [CustomizableTheme.dark(), CustomizableTheme.light()] {
            let name = theme.isDark ? "dark" : "light"
            let topics = [
                Self.topic("Lisbon trip"), Self.topic("Quarterly report outline"), Self.topic("Dentist appointment"),
                Self.topic("Looking for a new monitor", isSaving: true),
            ]
            try await draw("sidebar-\(name)", width: 260, height: 220, theme) {
                VStack(spacing: 0) {
                    HomeSidebarSection(
                        home: HomeSidebar(
                            topics: topics, openTopicIDs: [topics[1].id], isShown: true, onOpen: {}, onToggle: { _ in },
                            actions: nil),
                        query: "")
                }
            }
            try await draw("mode-\(name)", width: 360, height: 300, theme) {
                OrchestratorModeCard(mode: .agent, isBusy: false, onHeightChange: { _ in }, onChoose: { _ in }).padding(12)
            }
            for isAvailable in [true, false] {
                try await draw("context-\(name)-\(isAvailable ? "ready" : "waiting")", width: 380, height: 520, theme) {
                    contextCard(isAvailable: isAvailable).padding(12)
                }
            }
            try await draw("transcript-\(name)", width: 640, height: 150, theme) {
                VStack(spacing: 8) {
                    TopicRow(title: "Looking for a new monitor", isSaving: true, theme: theme)
                    TopicRow(title: "Lisbon trip · 12 messages", isSaving: false, theme: theme)
                    TopicEnd(theme: theme).frame(height: NativeTopicEndView.height)
                }.padding(12)
            }
        }
    }

    private func contextCard(isAvailable: Bool) -> some View {
        ContextBreakdownPopover(
            breakdown: ContextBreakdown(
                context: [
                    .init(id: "base", label: "Instructions", tokens: 5200, tint: .indigo),
                    .init(id: "tools", label: "Tools", tokens: 6100, tint: .orange),
                    .init(id: "memory", label: "Memory", tokens: 800, tint: .blue),
                ],
                messages: [
                    .init(id: "topics", label: "Topics", tokens: 900, tint: .teal),
                    .init(id: "conversation", label: "Conversation", tokens: 9400, tint: .gray),
                ]),
            maxTokens: 200_000, modelMaxTokens: 262_144, modelLimitSource: nil, isStreaming: false, isNearLimit: false,
            isHardOverflow: false, formatTokenCount: { $0 >= 1000 ? String(format: "%.1fk", Double($0) / 1000) : "\($0)" },
            startFresh: StartFresh(isAvailable: isAvailable, filedTokens: 41_300, save: {}, discard: {}))
    }

    private func draw<V: View>(
        _ name: String, width: CGFloat, height: CGFloat, _ theme: CustomizableTheme, @ViewBuilder _ view: () -> V
    ) async throws {
        let size = NSRect(x: 0, y: 0, width: width, height: height)
        let host = NSHostingView(
            rootView: view().frame(width: width, height: height, alignment: .topLeading)
                .background(theme.surface.canvas).environment(\.theme, theme))
        host.frame = size
        let window = NSWindow(contentRect: size, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(700))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["AGENT_MODE_RENDER_DIR"] {
            try image.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        var colors: Set<String> = []
        for x in stride(from: 0, to: image.pixelsWide, by: 4) {
            for y in stride(from: 0, to: image.pixelsHigh, by: 4) {
                if let color = image.colorAt(x: x, y: y) { colors.insert("\(color)") }
            }
        }
        #expect(colors.count > 8, "\(name) is blank")
    }

    private struct TopicRow: NSViewRepresentable {
        let title: String
        let isSaving: Bool
        let theme: CustomizableTheme

        func makeNSView(context _: Context) -> NativeActivityGroupView { NativeActivityGroupView() }
        func updateNSView(_ view: NativeActivityGroupView, context _: Context) {
            view.configure(
                children: [], title: title, isSaving: isSaving, expandedIds: [], width: 616, theme: theme, isStreaming: false,
                blockId: title, sessionRedactions: [:], onToggleChild: { _ in }, onToggle: {}, onHeightChanged: {})
        }
    }

    private struct TopicEnd: NSViewRepresentable {
        let theme: CustomizableTheme

        func makeNSView(context _: Context) -> NativeTopicEndView { NativeTopicEndView() }
        func updateNSView(_ view: NativeTopicEndView, context _: Context) { view.configure(theme: theme) {} }
    }
}
