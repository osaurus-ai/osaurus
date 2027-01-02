//
//  AgentModeChatTests.swift
//  osaurusTests
//
//  A real chat in agent mode, with a scripted model: what it sends, what the
//  user reads at the step cap, and what is left in memory. Router mode sends
//  none of it.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct AgentModeChatTests {
    private nonisolated static let rawCall = #"<tool_call>{"name": "calculate", "arguments": {}}</tool_call>"#

    /// Answers, or calls `calculate` on every request. Without tools it
    /// writes the call as text, as a real model does.
    private actor Engine: ChatEngineProtocol {
        let calls: Bool
        private(set) var requests: [ChatCompletionRequest] = []

        init(calls: Bool) { self.calls = calls }

        func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
            if request.warmupPrefill == true { return AsyncThrowingStream { $0.finish() } }
            requests.append(request)
            let step = requests.count
            let offered = request.tools?.isEmpty == false
            return AsyncThrowingStream { [calls] c in
                if calls, offered {
                    c.finish(
                        throwing: ServiceToolInvocation(
                            toolName: "calculate", jsonArguments: #"{"expression":"\#(step)+1"}"#,
                            toolCallId: "call_\(step)"))
                } else {
                    c.yield(calls ? AgentModeChatTests.rawCall : "Answer \(step).")
                    c.finish()
                }
            }
        }

        func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
            throw NSError(domain: "AgentModeChatTests", code: 1)
        }
    }

    private func run(_ mode: OrchestratorMode, _ body: @MainActor (ChatWindowState) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("home-chat")
                defer { lease.release() }
                ConfigurationDomainBootstrap.registerBuiltIns()
                DefaultAgentConfigurationStore.save(.init(autonomousExec: .init(enabled: false)))
                DefaultAgentConfigurationStore.resetCacheForTests()
                AgentManager.shared.refresh()
                let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
                if mode == .agent {
                    ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                        AgentManager.shared.setOrchestratorMode(.agent)
                    }
                }
                defer {
                    CapabilityIndexIdleRebuilder.shared.stop()
                    CapabilityIndexStore._resetForTests()
                    window.session.stop()
                }
                try await body(window)
            }
        }
    }

    private func send(_ texts: [String], to session: ChatSession, engine: Engine) async throws {
        session.forceChatEngineRouteForTests = true
        session.toolsDisabledForTestingOverride = false
        session.chatEngineFactory = { _ in engine }
        for text in texts {
            let before = await engine.requests.count
            // A picker refresh may replace a model that isn't installed.
            session.selectedModel = "agent-mode-fixture"
            session.send(text)
            for _ in 0..<1200 {
                if await engine.requests.count > before, !session.isStreaming { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            await session.currentSendTaskForTesting?.value
            try #require(!session.isStreaming)
        }
    }

    private func names(_ request: ChatCompletionRequest) -> Set<String> { Set(request.tools?.map(\.function.name) ?? []) }

    @Test func aTurnGoesThroughTheGatewayAndOnlyAddsToTheLast() async throws {
        try await run(.agent) { window in
            let engine = Engine(calls: false)
            try await send(["First question.", "Second question.", "Third question."], to: window.session, engine: engine)
            let requests = await engine.requests
            try #require(requests.count == 3)
            #expect(window.session.homeThread != nil)
            for request in requests {
                #expect(names(request).isSuperset(of: [CapabilityGatewayTool.toolName, ReadFoldTool.toolName, "osaurus_config"]))
                #expect(!names(request).contains(ConfiguratorHandoffTool.toolName))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            for (earlier, later) in zip(requests, requests.dropFirst()) {
                #expect(try encoder.encode(earlier.tools) == encoder.encode(later.tools))
                let sent = try earlier.messages.map(encoder.encode)
                #expect(try Array(later.messages.map(encoder.encode).prefix(sent.count)) == sent)
            }
        }
    }

    @Test func aRouterTurnHasNoneOfIt() async throws {
        try await run(.router) { window in
            let engine = Engine(calls: false)
            try await send(["First question."], to: window.session, engine: engine)
            let request = try #require(await engine.requests.first)
            #expect(window.session.homeThread == nil)
            #expect(names(request).contains(ConfiguratorHandoffTool.toolName))
            #expect(names(request).isDisjoint(with: [CapabilityGatewayTool.toolName, ReadFoldTool.toolName, "osaurus_config"]))
            #expect(!CapabilityIndexIdleRebuilder.shared.isWatching)
        }
    }

    /// Settings, the search index, and `/mcp/tools` all list from here.
    @Test func itsToolsAreInNoList() {
        let own = ToolRegistry.orchestratorOwnToolNames
        let registry = ToolRegistry.shared
        #expect(registry.specs(forTools: Array(own)).count == own.count)
        #expect(own.isDisjoint(with: registry.listTools().map(\.name)))
        #expect(registry.toolCount == registry.listTools().count)
        for name in own { #expect(registry.requiresAgentContext(name), "\(name) reachable from /mcp/call") }
    }

    @Test func atTheStepCapTheUserReadsTheStandardMessage() async throws {
        try await run(.agent) { window in
            var chat = ChatConfigurationStore.load()
            chat.maxToolAttempts = 2
            ChatConfigurationStore.save(chat)
            let engine = Engine(calls: true)
            try await send(["Add these."], to: window.session, engine: engine)
            let requests = await engine.requests
            #expect(requests.count == 3)
            #expect(requests.last.map(names) == requests.first.map(names))
            let replies = window.session.turns.filter { $0.role == .assistant }
            #expect(replies.last?.content == AgentToolLoop.iterationCapEmptyWrapUpText)
            #expect(!replies.contains { $0.content.contains("<tool_call>") })
            #expect(window.session.turns.count { $0.role == .tool } == 2, "the call at the cap isn't run")
        }
    }

    @Test func atTheStepCapInRouterModeTheUserReadsTheStandardMessage() async throws {
        try await run(.router) { window in
            var chat = ChatConfigurationStore.load()
            chat.maxToolAttempts = 2
            ChatConfigurationStore.save(chat)
            let engine = Engine(calls: true)
            try await send(["Add these."], to: window.session, engine: engine)
            let requests = await engine.requests
            try #require(requests.count == 3)
            #expect(requests.last.map(names) == requests.first.map(names))
            #expect(requests.last?.tool_choice == .auto)
            #expect(requests.last?.messages.last?.content?.contains(AgentToolLoop.iterationCapWrapUpNotice) == true)
            let replies = window.session.turns.filter { $0.role == .assistant }
            #expect(replies.last?.content == AgentToolLoop.iterationCapEmptyWrapUpText)
            #expect(window.session.turns.last?.pendingToolName == nil)
            #expect(!replies.contains { $0.content.contains("<tool_call>") })
            #expect(window.session.turns.count { $0.role == .tool } == 2, "the call at the cap isn't run")
        }
    }

    @Test func aNewProjectChatDoesNotTakeTheConversationIntoTheProject() async throws {
        try await run(.agent) { window in
            window.startNewChat(in: Project(name: "Trip"))
            #expect(window.isOnHomeConversation)
            #expect(window.session.projectId == nil)
        }
    }

    @Test func theConversationLeavesItsEpisodesToItsFolds() async throws {
        try await run(.agent) { window in
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            var memory = MemoryConfiguration.default
            memory.enabled = true
            memory.extractionMode = .manual
            MemoryConfigurationStore.save(memory)
            var chat = ChatConfigurationStore.load()
            chat.coreModelName = "fixture-distiller"
            chat.coreModelProvider = nil
            ChatConfigurationStore.save(chat)
            await MemoryService.shared.setDistillGenerateOverrideForTests { _, _ in
                #"{"episode":{"summary":"A talk.","topics":[],"decisions":[],"action_items":[],"salience":0.5},"entities":[],"pinned_candidates":[],"identity_facts":["User's name is Eric"]}"#
            }
            let agent = Agent.defaultId.uuidString
            let words = String(repeating: "My name is Eric and I like long walks. ", count: 12)
            let home = try #require(ChatWindowState.homeConversationId).uuidString
            let other = UUID().uuidString
            for conversation in [home, other] {
                await MemoryService.shared.bufferTurn(
                    userMessage: words, assistantMessage: "Noted.", agentId: agent, conversationId: conversation)
                _ = await MemoryService.shared.flushSessionAndWait(agentId: agent, conversationId: conversation)
            }
            let episodes = try MemoryDatabase.shared.loadEpisodes(agentId: agent, days: 1, limit: 10)
            let pending = try MemoryDatabase.shared.loadPendingSignals(conversationId: home)
            let identity = try MemoryDatabase.shared.loadIdentity()
            await MemoryService.shared.setDistillGenerateOverrideForTests(nil)
            MemoryDatabase.shared.close()
            MemoryConfigurationStore.invalidateCache()
            #expect(episodes.map(\.conversationId) == [other])
            #expect(pending.isEmpty)
            #expect(identity?.overrides == ["User's name is Eric"])
        }
    }
}
