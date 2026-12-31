import Foundation
import Testing

@testable import OsaurusCore

/// A helper report delivered as `.hostContinuation` is host text, not user
/// words. In the bb10 native replay the report's own words recalled a stale
/// pinned fact (a completed task's instruction stored verbatim), froze it onto
/// the report as a fresh `[Memory]` block, and the parent re-ran that task
/// instead of summarizing the helper's result. Every earlier report had also
/// been buffered as a `userMessage`, which is how the distiller kept minting
/// "facts" about the delegation itself.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostContinuationMemoryProvenanceTests {
    private nonisolated static let modelID = "fixture/report-memory-parent"

    /// Exact pinned facts from the replay's memory DB (agent 0…01).
    private static let staleInstruction =
        "Use file_read to read probe.json in the working folder. Return its current value without modifying any file."
    private static let staleDelegationFact =
        "Delegate sent to Responses Proof Worker with specific instructions and BG_TOKEN_9 returned."

    private actor Capture {
        private(set) var messages: [[ChatMessage]] = []
        func record(_ batch: [ChatMessage]) { messages.append(batch) }
    }

    private actor DistillPrompts {
        private(set) var values: [String] = []
        func record(_ prompt: String) { values.append(prompt) }
    }
    private struct Service: ResponsesGenerationService {
        let capture: Capture
        var id: String { HostContinuationMemoryProvenanceTests.modelID }
        func isAvailable() -> Bool { true }
        func handles(requestedModel: String?) -> Bool { requestedModel == id }
        func generateOneShot(messages: [ChatMessage], parameters: GenerationParameters, requestedModel: String?) async throws -> String {
            throw NSError(domain: "unexpected-legacy", code: 1)
        }
        func streamDeltas(messages: [ChatMessage], parameters: GenerationParameters, requestedModel: String?, stopSequences: [String]) async throws -> AsyncThrowingStream<String, Error> {
            throw NSError(domain: "unexpected-legacy", code: 2)
        }
        func streamResponses(messages: [ChatMessage], parameters: GenerationParameters, stopSequences: [String], tools: [OsaurusCore.Tool], toolChoice: ToolChoiceOption?, requestedModel: String?) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
            await capture.record(messages)
            return AsyncThrowingStream { continuation in
                continuation.yield(.outputTextDelta("The helper finished: BG_TOKEN_9."))
                continuation.yield(.responseCompleted(.init(responseID: "resp_report_memory_" + UUID().uuidString,
                    status: .completed, functionCalls: [], tokenCount: 9, tokensPerSecond: 20,
                    unclosedReasoning: false, stopReason: "stop", promptTokensPerSecond: nil, mtp: nil)))
                continuation.yield(.drained)
                continuation.finish()
            }
        }
    }

    private func seedStaleMemory() throws {
        MemoryConfigurationStore.invalidateCache()
        MemoryDatabase.shared.close()
        try MemoryDatabase.shared.openInMemory()
        var config = MemoryConfiguration.default
        config.enabled = true
        config.relevanceGateMode = .heuristic
        MemoryConfigurationStore.save(config)
        let agentKey = Agent.defaultId.uuidString
        try MemoryDatabase.shared.insertPinnedFact(
            PinnedFact(agentId: agentKey, content: Self.staleDelegationFact, salience: 0.8))
        try MemoryDatabase.shared.insertPinnedFact(
            PinnedFact(agentId: agentKey, content: Self.staleInstruction, salience: 0.8))
    }

    private func helperReport(workerSessionID: UUID) -> String {
        "[Host result] Your run_workflow hand-off to Responses Proof Worker finished "
            + "(session_id \(workerSessionID)): BG_TOKEN_9"
    }

    /// Bounded wait. In a full-suite process an earlier warm-up can route a
    /// send through the async pre-send handshake, and run cleanup can trail
    /// the awaited run task, so neither "send returned" nor "task finished"
    /// means the session is idle.
    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0 ..< 400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func composerSkipsRecallOnlyWhenTheTurnIsHostAuthored() async throws {
        try await ChatHistoryTestStorage.run {
            try seedStaleMemory()
            defer {
                MemoryDatabase.shared.close()
                MemoryConfigurationStore.invalidateCache()
            }
            await MemoryContextAssembler.shared.invalidateCache()
            let report = helperReport(workerSessionID: UUID())

            // Control: recall keyed on the report's words still recalls the
            // fact that shares its content words (Responses, Proof, Worker,
            // BG_TOKEN_9). The stale instruction shares only function words
            // with the report, which recall no longer matches on
            // (`FTSQueryTerms`, `MemoryDistillQualityTests`).
            let keyedOnReport = await SystemPromptComposer.composeChatContext(ComposeRequest(
                agentId: Agent.defaultId, executionMode: .none, model: Self.modelID,
                query: report, toolsDisabled: true))
            try #require(keyedOnReport.memorySection?.contains(Self.staleDelegationFact) == true,
                "Control: the fixture must recall memory from the report's own words")
            #expect(keyedOnReport.memorySection?.contains(Self.staleInstruction) == false)

            let hostAuthored = await SystemPromptComposer.composeChatContext(ComposeRequest(
                agentId: Agent.defaultId, executionMode: .none, model: Self.modelID,
                query: report, toolsDisabled: true, recallsMemory: false))
            #expect(hostAuthored.memorySection == nil)
        }
    }

    @Test func actualDelegatedSessionPersistsProvenanceBeforeDistillation() async throws {
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("delegated-memory-origin")
                defer { lease.release() }
                let previousScan = ModelManager.scanLocalModelsOverrideForTests
                let previousExternal = ExternalModelLocator.testRootsOverride
                ExternalModelLocator.testRootsOverride = []
                ExternalModelLocator.invalidateInMemory()
                _ = ExternalModelLocator.rescan()
                ModelManager.scanLocalModelsOverrideForTests = { _ in [
                    MLXModel(id: Self.modelID, name: "Memory provenance fixture", description: "Runnable metadata fixture",
                        downloadURL: "https://example.invalid/memory-provenance")
                ] }
                ModelManager.invalidateLocalModelsCache()
                _ = await ModelManager.discoverLocalModelsOffMain()
                defer {
                    ModelManager.scanLocalModelsOverrideForTests = previousScan
                    ExternalModelLocator.testRootsOverride = previousExternal
                    ExternalModelLocator.invalidateInMemory()
                    ModelManager.invalidateLocalModelsCache()
                }
                DefaultAgentConfigurationStore.save(.init(defaultModel: Self.modelID,
                    autonomousExec: .init(enabled: false), toolSelectionMode: .manual, manualToolNames: []))
                DefaultAgentConfigurationStore.resetCacheForTests()
                AgentManager.shared.refresh()
                MemoryConfigurationStore.invalidateCache()
                MemoryDatabase.shared.close()
                try MemoryDatabase.shared.open()
                var config = MemoryConfiguration.default
                config.enabled = true
                config.extractionMode = .manual
                MemoryConfigurationStore.save(config)
                var chatConfig = ChatConfigurationStore.load()
                chatConfig.coreModelName = "fixture-distiller"
                chatConfig.coreModelProvider = nil
                ChatConfigurationStore.save(chatConfig)
                defer {
                    MemoryDatabase.shared.close()
                    MemoryConfigurationStore.invalidateCache()
                }
                try #require(!AgentManager.shared.effectiveMemoryDisabled(for: Agent.defaultId))
                let prompts = DistillPrompts()
                let reply = """
                    {"episode":{"summary":"A completed fixture conversation.","topics":[],"decisions":[],
                    "action_items":[],"salience":0.5},"entities":[],"pinned_candidates":[],
                    "identity_facts":["User's name is Eric"]}
                    """
                await MemoryService.shared.setDistillGenerateOverrideForTests { prompt, _ in
                    await prompts.record(prompt)
                    return reply
                }
                // Also reset on a failed assertion before releasing storage.
                do {
                    let capture = Capture()
                    let engine = ChatEngine(services: [Service(capture: capture)],
                        installedModelsProvider: { [] }, remoteServicesProvider: { [] })
                    let agentKey = Agent.defaultId.uuidString
                    for (index, origin) in [SessionSource.delegation, .chat].enumerated() {
                        let execution = ExecutionContext(agentId: Agent.defaultId, source: origin)
                        let session = execution.chatSession
                        session.selectedModel = Self.modelID
                        session.forceChatEngineRouteForTests = true
                        session.toolsDisabledForTestingOverride = true
                        session.chatEngineFactory = { _ in engine }
                        let task = (["My name is Eric."] + Array(repeating:
                            "Summarize this completed fixture conversation without running tools.", count: 4))
                            .joined(separator: " ")
                        await execution.start(prompt: task)
                        try await waitUntil { await capture.messages.count >= index + 1 && !session.isStreaming }
                        if let send = session.currentSendTaskForTesting { await send.value }
                        try #require(await capture.messages.count == index + 1)
                        try #require(session.lastStreamError == nil)
                        let conversation = try #require(session.sessionId).uuidString
                        try await waitUntil {
                            (try? MemoryDatabase.shared.loadPendingSignals(conversationId: conversation).count) == 1
                        }
                        let signals = try MemoryDatabase.shared.loadPendingSignals(conversationId: conversation)
                        try #require(signals.count == 1)
                        #expect(signals[0].userMessage == task)
                        // The ordinary common-buffer session tracking stays intact;
                        // real ChatSession workers do not add a second legacy record.
                        #expect(await MemoryService.shared.activeConversationId(forAgent: agentKey) == conversation)
                        MemoryDatabase.shared.close()
                        try MemoryDatabase.shared.open()
                        #expect(try MemoryDatabase.shared.isDelegatedConversation(conversation) == (origin == .delegation))
                        #expect(try MemoryDatabase.shared.loadPendingSignals(conversationId: conversation).count == 1)
                        let result = await MemoryService.shared.flushSessionAndWait(
                            agentId: agentKey, conversationId: conversation)
                        let episodeID = try #require(result.episodeId, "Distillation did not complete: \(result)")
                        #expect(result == .distilled(episodeId: episodeID, pinned: 0,
                            identityFacts: origin == .delegation ? 0 : 1))
                        let prompt = try #require(await prompts.values.last)
                        if origin == .delegation {
                            #expect(prompt.contains("\nDelegating agent: " + task))
                            #expect(!prompt.contains("\nUser: "))
                            #expect((try MemoryDatabase.shared.loadIdentity())?.overrides ?? [] == [])
                        } else {
                            #expect(prompt.contains("\nUser: " + task))
                            #expect((try MemoryDatabase.shared.loadIdentity())?.overrides == ["User's name is Eric"])
                        }
                    }
                } catch {
                    await MemoryService.shared.setDistillGenerateOverrideForTests(nil)
                    throw error
                }
                await MemoryService.shared.setDistillGenerateOverrideForTests(nil)
            }
        }
    }

    @Test func messageFromAnotherDeviceAndDelegatedTaskAreRecordedAsWritten() async throws {
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("host-report-memory")
                defer { lease.release() }
                let previousScan = ModelManager.scanLocalModelsOverrideForTests
                let previousExternal = ExternalModelLocator.testRootsOverride
                ExternalModelLocator.testRootsOverride = []
                ExternalModelLocator.invalidateInMemory()
                _ = ExternalModelLocator.rescan()
                ModelManager.scanLocalModelsOverrideForTests = { _ in [
                    MLXModel(id: Self.modelID, name: "Report memory fixture", description: "Runnable metadata fixture",
                        downloadURL: "https://example.invalid/report-memory-parent")
                ] }
                ModelManager.invalidateLocalModelsCache()
                _ = await ModelManager.discoverLocalModelsOffMain()
                defer {
                    ModelManager.scanLocalModelsOverrideForTests = previousScan
                    ExternalModelLocator.testRootsOverride = previousExternal
                    ExternalModelLocator.invalidateInMemory()
                    ModelManager.invalidateLocalModelsCache()
                }
                DefaultAgentConfigurationStore.save(.init(defaultModel: Self.modelID,
                    autonomousExec: .init(enabled: false), toolSelectionMode: .auto))
                DefaultAgentConfigurationStore.resetCacheForTests()
                AgentManager.shared.refresh()

                try seedStaleMemory()
                defer {
                    MemoryDatabase.shared.close()
                    MemoryConfigurationStore.invalidateCache()
                }
                await MemoryContextAssembler.shared.invalidateCache()
                try #require(!AgentManager.shared.effectiveMemoryDisabled(for: Agent.defaultId))

                let capture = Capture()
                let engine = ChatEngine(services: [Service(capture: capture)],
                    installedModelsProvider: { [] }, remoteServicesProvider: { [] })
                @MainActor func session(_ turns: [ChatTurn]) -> ChatSession {
                    let session = ChatSession()
                    session.selectedModel = Self.modelID
                    session.forceChatEngineRouteForTests = true
                    session.chatEngineFactory = { _ in engine }
                    session.turns = turns
                    session.sessionId = UUID()
                    return session
                }
                @MainActor func finish(_ session: ChatSession, requests: Int) async throws {
                    try await waitUntil { await capture.messages.count >= requests && !session.isStreaming }
                    if let task = session.currentSendTaskForTesting { await task.value }
                }
                @MainActor func recorded(
                    by session: ChatSession
                ) async throws -> (transcript: [TranscriptTurn], signals: [PendingSignal]) {
                    let sessionId = session.sessionId
                    let id = try #require(sessionId).uuidString
                    try await waitUntil {
                        let rows = try? MemoryDatabase.shared.loadTranscriptForConversation(conversationId: id)
                        let signals = try? MemoryDatabase.shared.loadPendingSignals(conversationId: id)
                        return rows?.count == 2 && signals?.count == 1
                    }
                    return (
                        try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: id),
                        try MemoryDatabase.shared.loadPendingSignals(conversationId: id)
                    )
                }

                // A run asked for on the phone: the message is already in the
                // chat, so the run sends no text.
                let asked = "My warranty number is WARRANTY-55."
                let synced = session([ChatTurn(role: .user, content: asked)])
                ChatExecutionContext.$syncReviewerScope.withValue("scope") { synced.send("") }
                try await finish(synced, requests: 1)
                let fromPhone = try await recorded(by: synced)
                #expect(fromPhone.transcript.map(\.role) == ["user", "assistant"])
                #expect(fromPhone.transcript.first?.content == asked)
                #expect(fromPhone.signals.map(\.userMessage) == [asked])

                // Regenerate sends no text either, and its turn is not new.
                let again = session([ChatTurn(role: .user, content: "Already recorded.")])
                again.send("")
                try await finish(again, requests: 2)
                try await Task.sleep(for: .milliseconds(200))
                let againId = again.sessionId
                let regenerated = try #require(againId).uuidString
                #expect(try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: regenerated).isEmpty)

                // A delegated task is stored without its contract.
                let delegated = session([])
                delegated.source = .delegation
                delegated.send(AgentDelegationDispatcher.delegatedPrompt(input: "Explain the word lantern."))
                try await finish(delegated, requests: 3)
                let sent = await capture.messages.last?.last(where: { $0.role == "user" })?.content
                #expect(sent?.contains("[Delegated task]") == true, "the agent still gets the contract")
                let task = try await recorded(by: delegated)
                #expect(task.transcript.first?.content == "Explain the word lantern.")
                #expect(task.signals.map(\.userMessage) == ["Explain the word lantern."])
            }
        }
    }

    @Test func helperReportIsNeitherRecalledAgainstNorRecordedAsTheUser() async throws {
        try await ChatHistoryTestStorage.run {
            try await DynamicCatalogTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("host-report-memory")
                defer { lease.release() }
                let previousScan = ModelManager.scanLocalModelsOverrideForTests
                let previousExternal = ExternalModelLocator.testRootsOverride
                ExternalModelLocator.testRootsOverride = []
                ExternalModelLocator.invalidateInMemory()
                _ = ExternalModelLocator.rescan()
                ModelManager.scanLocalModelsOverrideForTests = { _ in [
                    MLXModel(id: Self.modelID, name: "Report memory fixture", description: "Runnable metadata fixture",
                        downloadURL: "https://example.invalid/report-memory-parent")
                ] }
                ModelManager.invalidateLocalModelsCache()
                _ = await ModelManager.discoverLocalModelsOffMain()
                defer {
                    ModelManager.scanLocalModelsOverrideForTests = previousScan
                    ExternalModelLocator.testRootsOverride = previousExternal
                    ExternalModelLocator.invalidateInMemory()
                    ModelManager.invalidateLocalModelsCache()
                }
                DefaultAgentConfigurationStore.save(.init(defaultModel: Self.modelID,
                    autonomousExec: .init(enabled: false), toolSelectionMode: .auto))
                DefaultAgentConfigurationStore.resetCacheForTests()
                AgentManager.shared.refresh()

                try seedStaleMemory()
                defer {
                    MemoryDatabase.shared.close()
                    MemoryConfigurationStore.invalidateCache()
                }
                await MemoryContextAssembler.shared.invalidateCache()
                try #require(!AgentManager.shared.effectiveMemoryDisabled(for: Agent.defaultId))

                let capture = Capture()
                let engine = ChatEngine(services: [Service(capture: capture)],
                    installedModelsProvider: { [] }, remoteServicesProvider: { [] })
                let session = ChatSession()
                session.selectedModel = Self.modelID
                session.forceChatEngineRouteForTests = true
                session.toolsDisabledForTestingOverride = false
                session.chatEngineFactory = { _ in engine }
                session.turns = [ChatTurn(role: .user, content: "Delegate a bounded task in the background."),
                    ChatTurn(role: .assistant, content: "The worker is running.")]

                let workerSessionID = UUID()
                let report = helperReport(workerSessionID: workerSessionID)
                session.send(report, taskIntent: .hostContinuation)
                try await waitUntil { await capture.messages.count >= 1 && !session.isStreaming }
                if let task = session.currentSendTaskForTesting { await task.value }

                var batches = await capture.messages
                try #require(batches.count == 1)
                let reportMessage = try #require(batches[0].last(where: { $0.role == "user" })?.content)
                #expect(reportMessage.hasSuffix(report))
                #expect(!reportMessage.contains("[Memory]"))
                #expect(!batches[0].contains { $0.content?.contains(Self.staleInstruction) == true })

                // Host provenance must not stick: the next genuine user turn
                // still recalls memory keyed on what the user typed.
                let followUp = "What did the Responses Proof Worker return?"
                try await waitUntil { !session.isStreaming }
                // In a full-suite process a picker refresh driven by another
                // suite's catalog work can renormalize the selection to the
                // always-present Foundation model between sends (observed:
                // "Model 'foundation' is not installed"). Pin the fixture.
                session.selectedModel = Self.modelID
                session.send(followUp)
                try await waitUntil { await capture.messages.count >= 2 && !session.isStreaming }
                if let task = session.currentSendTaskForTesting { await task.value }
                batches = await capture.messages
                try #require(batches.count == 2,
                    "follow-up never reached the engine: streaming=\(session.isStreaming) error=\(session.lastStreamError ?? "nil")")
                let followUpMessage = try #require(batches[1].last(where: { $0.role == "user" })?.content)
                #expect(followUpMessage.hasSuffix(followUp))
                #expect(followUpMessage.contains("[Memory]"))
                #expect(followUpMessage.contains(Self.staleDelegationFact))

                // Write side. The follow-up's records are the positive control
                // that this session's memory writes ran; the report turn,
                // written earlier, must contribute no user-attributed record.
                let conversationId = try #require(session.sessionId).uuidString
                var signals: [PendingSignal] = []
                var transcript: [TranscriptTurn] = []
                for _ in 0 ..< 200 {
                    signals = try MemoryDatabase.shared.loadPendingSignals(conversationId: conversationId)
                    transcript = try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: conversationId)
                    let followUpWritten = signals.contains { $0.userMessage == followUp }
                        && transcript.contains { $0.role == "user" && $0.content == followUp }
                    let bothRepliesIndexed = transcript.filter { $0.role == "assistant" }.count == 2
                    if followUpWritten && bothRepliesIndexed { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(signals.contains { $0.userMessage == followUp },
                    "Control: the genuine follow-up must be buffered for distillation")
                try #require(transcript.filter { $0.role == "assistant" }.count == 2,
                    "Control: the assistant's reply to the report is still indexed")
                #expect(!signals.contains { $0.userMessage.contains("[Helper report]") })
                #expect(transcript.filter { $0.role == "user" }.map(\.content) == [followUp])
                #expect(session.lastStreamError == nil)
            }
        }
    }
}
