//
//  AgentModeChatSupport.swift
//
//  A real chat window on the agent-mode conversation, with a scripted model.
//

import Foundation
import Testing

@testable import OsaurusCore

/// Answers "Answer N.", or what `reply` says for a request and its number.
actor ScriptedChatEngine: ChatEngineProtocol {
    enum Reply: Sendable {
        case text(String)
        case call(String, String)
    }

    private(set) var requests: [ChatCompletionRequest] = []
    private let reply: @Sendable (ChatCompletionRequest, Int) -> Reply?

    init(_ reply: @escaping @Sendable (ChatCompletionRequest, Int) -> Reply? = { _, _ in nil }) { self.reply = reply }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        if request.warmupPrefill == true { return AsyncThrowingStream { $0.finish() } }
        requests.append(request)
        let step = requests.count
        let answer = reply(request, step) ?? .text("Answer \(step).")
        return AsyncThrowingStream { c in
            switch answer {
            case .text(let text):
                c.yield(text)
                c.finish()
            case .call(let name, let arguments):
                c.finish(throwing: ServiceToolInvocation(toolName: name, jsonArguments: arguments, toolCallId: "call_\(step)"))
            }
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ScriptedChatEngine", code: 1)
    }
}

@MainActor
enum AgentModeChat {
    static func run(_ mode: OrchestratorMode = .agent, _ body: @MainActor (ChatWindowState) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("home-chat")
                defer { lease.release() }
                ConfigurationDomainBootstrap.registerBuiltIns()
                MemoryConfigurationStore.invalidateCache()
                MemoryDatabase.shared.close()
                try MemoryDatabase.shared.openInMemory()
                var memory = MemoryConfiguration.default
                memory.enabled = true
                memory.extractionMode = .manual
                MemoryConfigurationStore.save(memory)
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
                    MemoryDatabase.shared.close()
                    MemoryConfigurationStore.invalidateCache()
                }
                try await body(window)
            }
        }
    }

    static func send(_ texts: [String], to session: ChatSession, engine: ScriptedChatEngine) async throws {
        session.forceChatEngineRouteForTests = true
        session.toolsDisabledForTestingOverride = false
        session.chatEngineFactory = { _ in engine }
        for text in texts {
            let before = await engine.requests.count
            // A picker refresh may replace a model that isn't installed.
            session.selectedModel = "agent-mode-fixture"
            session.send(text)
            for _ in 0 ..< 1200 {
                if await engine.requests.count > before, !session.isStreaming { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            await session.currentSendTaskForTesting?.value
            try #require(!session.isStreaming)
        }
    }

    /// Waits for what a run leaves to a detached task.
    static func wait(_ what: String, _ condition: () throws -> Bool) async throws {
        for _ in 0 ..< 400 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for \(what)")
    }

    /// The user turns of the chat, oldest first.
    static func userTurns(_ session: ChatSession) -> [UUID] { session.turns.filter { $0.role == .user }.map(\.id) }
}
