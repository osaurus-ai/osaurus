//
//  ChatSessionCompactionTests.swift
//  osaurusTests
//
//  Session-level contracts for LLM context compaction gates:
//  - the manual Compact button is available whenever there is a compactable
//    span, independent of utilization;
//  - with no compaction model configured, runs fall back to the chat's
//    current model instead of opening the model-selection dialog;
//  - a FAILED auto-triggered (pre-send) compaction keeps the dialog up with
//    the draft intact instead of silently proceeding, and dismissing it
//    resumes the stashed send.
//
//  The fallback model is deliberately one no service handles, so every run
//  fails fast with `modelUnavailable(<model>)` — the error text names the
//  model that was actually chosen, which is the proof we want.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatSessionCompactionTests {
    private static let asyncTimeout: Duration = .seconds(15)
    private static let chatModel = "compaction-fallback-test-model"

    @Test("popover Retry cannot start a competing summary during an active stream")
    func retryDuringStreamingDoesNotStartSummary() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 4, charsPerTurn: 40)
            session.isStreaming = true
            session.retryCompaction()
            #expect(session.compactionState == .idle)
            #expect(session.conversationSummary == nil)
            session.isStreaming = false
        }
    }

    @Test("manual Compact is available at low utilization with no configured model")
    func manualCompactAvailableAtLowUtilization() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 4, charsPerTurn: 40)
            #expect(ContextCompactionService.configuredModelIdentifier() == nil)
            #expect(session.effectiveCompactionModelIdentifier == Self.chatModel)
            #expect(session.hasCompactableConversation)
            #expect(session.canManuallyCompactConversation)
            #expect(session.compactionState == .idle)
        }
    }

    @Test("manual run falls back to the chat model and reports failure inline")
    func manualRunUsesChatModelFallback() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 4, charsPerTurn: 40)

            session.requestManualCompaction()
            try await waitUntil(timeout: Self.asyncTimeout) {
                if case .failed = session.compactionState { return true }
                return false
            }
            guard case .failed(let message) = session.compactionState else {
                Issue.record("expected a failed compaction state")
                return
            }
            // The unavailable-model error names the model that was chosen:
            // the chat model, not a dialog request.
            #expect(message.contains(Self.chatModel))
            #expect(session.showCompactionDialog == false)
            #expect(session.hasPendingSendAfterCompaction == false)
            #expect(session.conversationSummary == nil)
        }
    }

    @Test("failed auto compaction keeps the dialog and draft; dismissing resumes the send")
    func failedAutoCompactionHoldsSendUntilDismissed() async throws {
        try await ChatHistoryTestStorage.run {
            // Small window so a modest transcript sits past the 85% auto gate.
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 4, charsPerTurn: 4_000)
            // A custom agent's chat: the Orchestrator's never auto-compacts.
            session.agentId = UUID()
            let engine = ImmediateAnswerChatEngine()
            session.chatEngineFactory = { _ in engine }
            let turnCountBefore = session.turns.count

            session.input = "one more question"
            session.sendCurrent()

            try await waitUntil(timeout: Self.asyncTimeout) {
                if case .failed = session.compactionState { return true }
                return false
            }
            // Auto path: the send was stashed, not performed; the dialog is
            // up in its failed state with the draft untouched.
            #expect(session.showCompactionDialog)
            #expect(session.hasPendingSendAfterCompaction)
            #expect(session.input == "one more question")
            #expect(session.turns.count == turnCountBefore)
            if case .failed(let message) = session.compactionState {
                #expect(message.contains(Self.chatModel))
            }

            // "Send without compacting" → the stashed send proceeds.
            session.cancelCompactionDialog()
            try await waitUntil(timeout: Self.asyncTimeout) {
                session.turns.count > turnCountBefore
            }
            #expect(session.showCompactionDialog == false)
            #expect(session.hasPendingSendAfterCompaction == false)
            #expect(session.compactionState == .idle)
            #expect(session.turns[turnCountBefore].role == .user)
            #expect(session.turns[turnCountBefore].content == "one more question")
            try await waitUntil(timeout: Self.asyncTimeout) { !session.isSendActiveForComposer }
        }
    }

    @Test("the Orchestrator's chat sends past the auto gate without compacting")
    func orchestratorChatNeverAutoCompacts() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 4, charsPerTurn: 4_000)
            #expect(session.usesOrchestratorContextPolicy)
            let engine = ImmediateAnswerChatEngine()
            session.chatEngineFactory = { _ in engine }
            let turnCountBefore = session.turns.count

            session.input = "one more question"
            session.sendCurrent()

            try await waitUntil(timeout: Self.asyncTimeout) {
                session.turns.count > turnCountBefore
            }
            #expect(session.showCompactionDialog == false)
            #expect(session.hasPendingSendAfterCompaction == false)
            #expect(session.compactionState == .idle)
            #expect(session.conversationSummary == nil)
            #expect(session.turns[turnCountBefore].content == "one more question")
            try await waitUntil(timeout: Self.asyncTimeout) { !session.isSendActiveForComposer }
        }
    }

    @Test("a prior failed compaction does not skip auto-compaction on the next user send")
    func failedStateDoesNotBlockAutoCompactionOnNextSend() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 4, charsPerTurn: 4_000)
            session.agentId = UUID()
            let engine = ImmediateAnswerChatEngine()
            session.chatEngineFactory = { _ in engine }
            let turnCountBefore = session.turns.count

            session.compactionState = .failed(message: "Compaction timed out")
            session.showCompactionDialog = false

            session.input = "Continue"
            session.sendCurrent()

            try await waitUntil(timeout: Self.asyncTimeout) {
                if case .failed(let message) = session.compactionState {
                    return message.contains(Self.chatModel)
                }
                return false
            }
            #expect(session.showCompactionDialog)
            #expect(session.hasPendingSendAfterCompaction)
            #expect(session.input == "Continue")
            #expect(session.turns.count == turnCountBefore)
            session.cancelCompactionDialog()
            try await waitUntil(timeout: Self.asyncTimeout) { !session.isSendActiveForComposer }
        }
    }

    @Test("idle completed tool batch is compactable manually and via retry")
    func completedToolBatchWithoutTrailingAssistantIsCompactable() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            session.turns = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1"], content: String(repeating: "data ", count: 5_000))
            session.isStreaming = false

            #expect(session.hasCompactableConversation)
            #expect(session.canManuallyCompactConversation)

            session.retryCompaction()
            try await waitUntil(timeout: Self.asyncTimeout) {
                if case .failed(let message) = session.compactionState {
                    return message.contains(Self.chatModel)
                }
                return false
            }
        }
    }

    @Test("mid-task compaction failure preserves history and settles back to idle")
    func midTaskCompactionFailurePreservesHistoryAndResetsToIdle() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            let agentId = UUID()
            session.agentId = agentId
            let placeholder = ChatTurn(role: .assistant, content: "")
            session.turns = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1"], content: String(repeating: "data ", count: 5_000))
                + [placeholder]
            let originalTurnIds = session.turns.map(\.id)
            let runId = UUID()
            session.setActiveRunIdForTests(runId)
            defer { session.setActiveRunIdForTests(nil) }

            var caughtError: Error?
            do {
                try await session.compactBeforeToolContinuation(
                    runId: runId,
                    assistantTurnId: placeholder.id,
                    historyTokens: 9_000,
                    historyBudget: 8_000,
                    invocation: ModelJobInvocation(parentModelName: Self.chatModel, source: .chat),
                    agentId: agentId
                )
            } catch {
                caughtError = error
            }

            #expect(caughtError != nil)
            #expect(caughtError?.localizedDescription.contains(Self.chatModel) == true)
            #expect(session.turns.map(\.id) == originalTurnIds)
            #expect(session.conversationSummary == nil)
            #expect(session.showCompactionDialog == false)
            guard case .failed(let message) = session.compactionState else {
                Issue.record("expected failed compaction state immediately after mid-task failure, got \(session.compactionState)")
                return
            }
            #expect(message.contains(Self.chatModel))

            try await waitUntil(timeout: Self.asyncTimeout) {
                session.compactionState == .idle
            }
        }
    }

    @Test("mid-task compaction failure is decoupled from stale resumeSendAfterCompaction")
    func midTaskFailureIgnoresStaleResumeSendFlag() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            let agentId = UUID()
            session.agentId = agentId
            let placeholder = ChatTurn(role: .assistant, content: "")
            session.turns = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1"], content: String(repeating: "data ", count: 5_000))
                + [placeholder]
            let runId = UUID()
            session.setActiveRunIdForTests(runId)
            session.setResumeSendAfterCompactionForTests(true)
            defer {
                session.setActiveRunIdForTests(nil)
                session.setResumeSendAfterCompactionForTests(false)
            }

            do {
                try await session.compactBeforeToolContinuation(
                    runId: runId,
                    assistantTurnId: placeholder.id,
                    historyTokens: 9_000,
                    historyBudget: 8_000,
                    invocation: ModelJobInvocation(parentModelName: Self.chatModel, source: .chat),
                    agentId: agentId
                )
                Issue.record("expected mid-task compaction to throw")
            } catch {
                #expect(error.localizedDescription.contains(Self.chatModel))
            }

            #expect(session.showCompactionDialog == false)
            #expect(session.hasPendingSendAfterCompaction)
            guard case .failed(let message) = session.compactionState else {
                Issue.record("expected failed compaction state, got \(session.compactionState)")
                return
            }
            #expect(message.contains(Self.chatModel))

            try await waitUntil(timeout: Self.asyncTimeout) {
                session.compactionState == .idle
            }
        }
    }

    @Test("incomplete or in-flight tool batch is not compactable manually")
    func incompleteOrStreamingToolBatchIsNotCompactable() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            let full = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1", "call-2"], content: String(repeating: "data ", count: 5_000))

            session.turns = Array(full.dropLast())
            session.isStreaming = false
            #expect(!session.hasCompactableConversation)
            #expect(!session.canManuallyCompactConversation)

            session.turns = full
            session.isStreaming = true
            #expect(!session.hasCompactableConversation)
            #expect(!session.canManuallyCompactConversation)
            session.isStreaming = false
        }
    }

    @Test("mid-task compaction failure ending with assistant error turn remains compactable")
    func midTaskFailureWithTrailingAssistantErrorIsCompactable() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: nil)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            session.turns = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1"], content: String(repeating: "data ", count: 5_000))
                + [ChatTurn(role: .assistant, content: "Compaction timed out after 180s.")]
            session.isStreaming = false
            #expect(session.hasCompactableConversation)
            #expect(session.canManuallyCompactConversation)
        }
    }

    @Test("stale run ID or pre-cancelled entry guard does not leave compaction stuck in failed")
    func staleRunAndCancelledTaskGuard() async throws {
        try await ChatHistoryTestStorage.run {
            clearCompactionModel(contextCap: 8_192)
            let session = makeSession(pairs: 0, charsPerTurn: 0)
            let agentId = UUID()
            session.agentId = agentId
            let placeholder = ChatTurn(role: .assistant, content: "")
            session.turns = [ChatTurn(role: .user, content: "inspect the large file")]
                + toolBatch(ids: ["call-1"], content: String(repeating: "data ", count: 5_000))
                + [placeholder]

            let activeRunId = UUID()
            let staleRunId = UUID()
            session.setActiveRunIdForTests(activeRunId)
            defer { session.setActiveRunIdForTests(nil) }
            session.compactionState = .failed(message: "existing failure")
            try await session.compactBeforeToolContinuation(
                runId: staleRunId,
                assistantTurnId: placeholder.id,
                historyTokens: 9_000,
                historyBudget: 8_000,
                invocation: ModelJobInvocation(parentModelName: Self.chatModel, source: .chat),
                agentId: agentId
            )
            #expect(session.compactionState == .failed(message: "existing failure"))

            // Exercises the pre-cancelled entry guard (`isRunActive` returns false
            // before entering `do/catch`; mid-summarize cancellation is handled by
            // `defer` because `isRunActive` also gates the `catch` block).
            session.compactionState = .idle
            let cancelledTask = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                try await session.compactBeforeToolContinuation(
                    runId: activeRunId,
                    assistantTurnId: placeholder.id,
                    historyTokens: 9_000,
                    historyBudget: 8_000,
                    invocation: ModelJobInvocation(parentModelName: Self.chatModel, source: .chat),
                    agentId: agentId
                )
            }
            try await cancelledTask.value
            #expect(session.compactionState == .idle)
        }
    }

    @Test("running, completed, or dialog-bound failed compaction does not re-enter auto-compaction")
    func activeOrDialogBoundCompactionBlocksAutoCompactOnSend() async throws {
        let states: [(ContextCompactionUIState, Bool)] = [
            (.running(.summarizing), false),
            (.completed(savedTokens: 500), false),
            (.needsModelSelection, false),
            (.failed(message: "showing dialog"), true),
        ]
        for (state, dialogOpen) in states {
            try await ChatHistoryTestStorage.run {
                clearCompactionModel(contextCap: 8_192)
                let session = makeSession(pairs: 4, charsPerTurn: 4_000)
                session.agentId = UUID()
                let engine = ImmediateAnswerChatEngine()
                session.chatEngineFactory = { _ in engine }
                session.compactionState = state
                session.showCompactionDialog = dialogOpen
                let turnCountBefore = session.turns.count

                session.input = "Continue"
                session.sendCurrent()

                try await waitUntil(timeout: Self.asyncTimeout) {
                    session.turns.count > turnCountBefore
                }
                #expect(session.showCompactionDialog == dialogOpen)
                #expect(session.hasPendingSendAfterCompaction == false)
                #expect(session.compactionState == state)
                try await waitUntil(timeout: Self.asyncTimeout) { !session.isSendActiveForComposer }
            }
        }
    }

    // MARK: - Helpers

    private func toolBatch(ids: [String], content: String) -> [ChatTurn] {
        let assistant = ChatTurn(role: .assistant, content: "")
        assistant.toolCalls = ids.map {
            ToolCall(id: $0, type: "function", function: .init(name: "read", arguments: "{}"))
        }
        return [assistant] + ids.map {
            let result = ChatTurn(role: .tool, content: content)
            result.toolCallId = $0
            return result
        }
    }

    private func clearCompactionModel(contextCap: Int?) {
        var cfg = ChatConfigurationStore.load()
        cfg.compactionModelProvider = nil
        cfg.compactionModelName = nil
        cfg.contextLengthCap = contextCap
        ChatConfigurationStore.save(cfg)
    }

    private func makeSession(pairs: Int, charsPerTurn: Int) -> ChatSession {
        let session = ChatSession()
        session.toolsDisabledForTestingOverride = true
        session.forceChatEngineRouteForTests = true
        session.selectedModel = Self.chatModel
        let filler = String(repeating: "lorem ipsum ", count: max(1, charsPerTurn / 12))
        for i in 0 ..< pairs {
            session.turns.append(ChatTurn(role: .user, content: "question \(i) \(filler)"))
            session.turns.append(ChatTurn(role: .assistant, content: "answer \(i) \(filler)"))
        }
        return session
    }
}

/// Answers immediately so the resumed send settles without a real model.
private actor ImmediateAnswerChatEngine: ChatEngineProtocol {
    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("ok")
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionCompactionTests", code: 1)
    }
}

@MainActor
private func waitUntil(
    timeout: Duration,
    _ predicate: @MainActor @escaping () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "ChatSessionCompactionTests", code: 3)
}
