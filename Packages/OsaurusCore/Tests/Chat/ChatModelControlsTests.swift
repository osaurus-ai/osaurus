import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatModelControlsTests {
    private let model = "fixture-org/fixture-model"
    private var key: String { ChatModelControls.key(for: model) }

    private func savedAgent() -> Agent {
        let agent = Agent(name: "Conversation controls", temperature: 0.23, maxTokens: 321,
            generationSettings: .init(topP: 0.81, topK: 17, minP: 0.04,
                repetitionPenalty: 1.1, frequencyPenalty: 0.2, presencePenalty: 0.3,
                seed: 42, stop: ["END"], reasoningEffort: "low",
                templateKwargs: ["extraction_schema": .string("kept")], speculativeDecoding: false),
            autonomousExec: .init(enabled: false))
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    private func session(for agent: Agent) -> ChatSession {
        let session = ChatSession()
        session.agentId = agent.id
        session.selectedModel = model
        return session
    }

    @Test("chat On/None overrides saved Off/Light without changing another chat or defaults")
    func twoChatsAndSavedDefaults() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = savedAgent()
            let first = session(for: agent)
            let second = session(for: agent)
            // Model selection deliberately saves the agent's preferred model. Complete
            // that setup before measuring the separate chat-control action below.
            _ = AgentStore.loadAll()
            #expect(AgentStore.load(id: agent.id)?.generationSettings == agent.generationSettings)
            let before = try JSONEncoder.osaurusCanonical(prettyPrinted: false).encode(AgentStore.load(id: agent.id))
            let file = OsaurusPaths.resolvePath(new: OsaurusPaths.agents(), legacy: "Personas")
                .appendingPathComponent("\(agent.id.uuidString).json")
            let diskBefore = try Data(contentsOf: file)
            let server = ServerController.runtimeSettingsForConfigureTool().settings
            let options = ModelOptionsStore.shared.storedExplicitOptions(for: model)
            first.updateModelControls([key: .init(reasoningEffort: "none", speculativeDecoding: true)])

            let controls = first.captureGenerationControls()
            #expect(controls.agentSettings?.speculativeDecoding == true)
            #expect(controls.reasoningEffort == "none")
            #expect(second.captureGenerationControls().agentSettings?.speculativeDecoding == false)
            #expect(second.captureGenerationControls().reasoningEffort == "low")
            let after = try JSONEncoder.osaurusCanonical(prettyPrinted: false).encode(AgentStore.load(id: agent.id))
            #expect(try JSONEncoder.osaurusCanonical(prettyPrinted: false).encode(AgentStore.load(id: agent.id)) == before)
            // Flush the real writer before comparing persisted bytes, not only its memoized value.
            _ = AgentStore.loadAll()
            let diskAfter = try Data(contentsOf: file)
            if let evidence = ProcessInfo.processInfo.environment["OSAURUS_TEST_EVIDENCE_DIR"] {
                let directory = URL(fileURLWithPath: evidence)
                    .appendingPathComponent("chat-agent-isolation-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try before.write(to: directory.appendingPathComponent("encoded-before.json"))
                try after.write(to: directory.appendingPathComponent("encoded-after.json"))
                try diskBefore.write(to: directory.appendingPathComponent("disk-before.json"))
                try diskAfter.write(to: directory.appendingPathComponent("disk-after.json"))
            }
            #expect(diskAfter == diskBefore)
            #expect(ServerController.runtimeSettingsForConfigureTool().settings == server)
            #expect(ModelOptionsStore.shared.storedExplicitOptions(for: model) == options)

            var request = ResponsesInferenceRequest(model: model, input: [])
            controls.apply(to: &request)
            #expect(request.context.speculativeDecoding == true)
            #expect(request.generation.reasoningEffort == "none")
            #expect(request.generation.temperature == 0.23)
            #expect(request.generation.topP == 0.81)
            #expect(request.generation.topK == 17)
            #expect(request.generation.minP == 0.04)
            #expect(request.generation.repetitionPenalty == 1.1)
            #expect(request.generation.frequencyPenalty == 0.2)
            #expect(request.generation.presencePenalty == 0.3)
            #expect(request.generation.seed == 42)
            #expect(request.generation.stop == ["END"])
            #expect(request.generation.templateKwargs == ["extraction_schema": .string("kept")])
            #expect(controls.maxOutputTokens == 321)
        }
    }

    @Test("reset inherits current saved values; full model IDs do not collide")
    func resetAndModelSwitch() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = savedAgent()
            let chat = session(for: agent)
            chat.updateModelControls([key: .init(enableThinking: false, speculativeDecoding: true),
                "another-org/fixture-model": .init(reasoningEffort: "high", speculativeDecoding: false)])
            chat.selectedModel = "FIXTURE-ORG/FIXTURE-MODEL"
            #expect(chat.captureGenerationControls().agentSettings?.enableThinking == false)
            #expect(chat.captureGenerationControls().agentSettings?.speculativeDecoding == true)
            chat.selectedModel = "another-org/fixture-model"
            #expect(chat.captureGenerationControls().reasoningEffort == "high")
            #expect(chat.captureGenerationControls().agentSettings?.speculativeDecoding == false)
            chat.selectedModel = model
            chat.updateModelControls([key: .init(speculativeDecoding: true)])
            #expect(chat.captureGenerationControls().reasoningEffort == "low")
            #expect(chat.captureGenerationControls().agentSettings?.speculativeDecoding == true)
            chat.updateModelControls([:])
            #expect(chat.captureGenerationControls().agentSettings == agent.generationSettings)
        }
    }

    @Test("reasoning kind replaces aliases and preserves unrelated template and sampling fields")
    func reasoningAliases() {
        let saved = AgentGenerationSettings(topK: 9, enableThinking: true, reasoningEffort: "high",
            templateKwargs: ["enable_thinking": .bool(true), "thinking": .bool(true),
                "reasoning_effort": .string("high"), "custom": .string("kept")])
        let thinking = ChatModelControls(enableThinking: false).applying(to: saved)
        #expect(thinking?.enableThinking == false)
        #expect(thinking?.reasoningEffort == nil)
        #expect(thinking?.templateKwargs == ["custom": .string("kept")])
        #expect(thinking?.topK == 9)
        let effort = ChatModelControls(reasoningEffort: "none").applying(to: saved)
        #expect(effort?.enableThinking == nil && effort?.reasoningEffort == "none")
        #expect(effort?.templateKwargs == ["custom": .string("kept")])
        #expect(saved.enableThinking == true && saved.reasoningEffort == "high")
        #expect(ChatModelControls(speculativeDecoding: false).applying(to: saved)?.templateKwargs == saved.templateKwargs)
        #expect(ChatModelControls().applying(to: nil) == nil)
    }

    @Test("queued turn and all reconstructed requests keep captured choices after UI edits")
    func queuedCapture() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = savedAgent()
            let chat = session(for: agent)
            chat.updateModelControls([key: .init(reasoningEffort: "none", speculativeDecoding: true)])
            chat.enqueueSend("Use the queued choices", attachments: [])
            let held = try #require(chat.queuedSend?.generationControls)
            chat.updateModelControls([key: .init(enableThinking: true, speculativeDecoding: false)])
            #expect(!chat.captureGenerationControls().matchesForSteering(held))
            let restored = try JSONDecoder().decode(ChatTurnGenerationControls.self, from: JSONEncoder().encode(held))
            for _ in 0..<3 {
                var request = ResponsesInferenceRequest(model: model, input: [])
                restored.apply(to: &request)
                #expect(request.context.speculativeDecoding == true)
                #expect(request.generation.reasoningEffort == "none")
                #expect(request.generation.topK == 17)
            }
            #expect(AgentStore.load(id: agent.id)?.generationSettings == agent.generationSettings)
        }
    }

    @Test("per-submission controls override chat reasoning without changing subsequent defaults")
    func oneSubmissionPrecedence() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = savedAgent()
            let chat = session(for: agent)
            chat.updateModelControls([key: .init(reasoningEffort: "none", speculativeDecoding: true)])
            let controls = chat.captureGenerationControls(overrides: .init(topP: 0.4, reasoningEffort: "medium"))
            var request = ResponsesInferenceRequest(model: model, input: [])
            controls.apply(to: &request)
            #expect(request.generation.reasoningEffort == "medium")
            #expect(request.generation.topP == 0.4)
            #expect(request.context.speculativeDecoding == true)
            #expect(chat.captureGenerationControls().reasoningEffort == "none")
            #expect(AgentStore.load(id: agent.id)?.generationSettings?.reasoningEffort == "low")
        }
    }

    @Test("conversation controls survive JSON and synced history reopen; legacy sessions inherit")
    func persistence() async throws {
        try await ChatHistoryTestStorage.run {
            let values: [String: ChatModelControls] = [key: .init(enableThinking: false, speculativeDecoding: false),
                "second/model": .init(reasoningEffort: "none", speculativeDecoding: true)]
            let data = ChatSessionData(selectedModel: model,
                turns: [ChatTurnData(id: UUID(), role: .user, content: "preserved history")], modelControls: values)
            let roundTrip = try JSONDecoder().decode(ChatSessionData.self, from: JSONEncoder().encode(data))
            #expect(roundTrip.modelControls == values)
            let sync = SyncService.shared
            let store = SyncConversationStore.shared
            _ = try sync.open()
            try store.saveSession(data)
            sync.close()
            _ = try sync.open()
            let loaded = try #require(store.loadSession(id: data.id))
            #expect(loaded.modelControls == values)
            #expect(loaded.turns.first?.content == "preserved history")
            var reset = loaded
            reset.modelControls = nil
            try store.saveSession(reset)
            #expect(store.loadSession(id: data.id)?.modelControls == nil)
            let chat = ChatSession()
            chat.load(from: loaded)
            #expect(chat.modelControls == values)
            chat.reset()
            #expect(chat.modelControls.isEmpty)
            let legacy = ChatSessionData(turns: [])
            let legacyBytes = try JSONEncoder().encode(legacy)
            #expect(try JSONDecoder().decode(ChatSessionData.self, from: legacyBytes).modelControls == nil)
            chat.load(from: legacy)
            #expect(chat.modelControls.isEmpty)
        }
    }

    // MARK: - Save as default

    private let thinkingModel = "OsaurusAI/Qwen3.6-35B-A3B-MXFP8"
    private let effortModel = "o3-mini"

    private func inheritingAgent(_ name: String) -> Agent {
        let agent = Agent(name: name, autonomousExec: .init(enabled: false))
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    /// Runs `body` with the per-model option store for `models` emptied, then restores it.
    private func withCleanModelOptions(_ models: [String], _ body: () throws -> Void) rethrows {
        let saved = models.map { ($0, ModelOptionsStore.shared.storedExplicitOptions(for: $0)) }
        for model in models { ModelOptionsStore.shared.saveOptions([:], for: model) }
        defer { for (model, options) in saved { ModelOptionsStore.shared.saveOptions(options ?? [:], for: model) } }
        try body()
    }

    @Test("Make default for the model reaches other agents' new chats; restore removes it")
    func saveToModelDefault() async throws {
        try await ChatHistoryTestStorage.run {
            try withCleanModelOptions([thinkingModel]) {
                let first = inheritingAgent("Inherits A")
                let second = inheritingAgent("Inherits B")
                let target = try ChatReasoningDefault.save(
                    .init(enableThinking: false), model: thinkingModel, agentId: first.id)
                #expect(target == .model)
                #expect(ModelOptionsStore.shared.loadOptions(for: thinkingModel)?["disableThinking"]?.boolValue == true)
                #expect(AgentStore.load(id: first.id)?.generationSettings?.hasReasoningOverride != true)

                let chat = ChatSession()
                chat.agentId = second.id
                chat.selectedModel = thinkingModel
                chat.activeModelOptions = ModelOptionsStore.shared.loadOptions(for: thinkingModel) ?? [:]
                #expect(chat.captureGenerationControls().enableThinking == false)

                ModelOptionsSnapshot.clearReasoningDefault(model: thinkingModel)
                #expect(ModelOptionsStore.shared.storedExplicitOptions(for: thinkingModel) == nil)
                chat.activeModelOptions = ModelOptionsStore.shared.loadOptions(for: thinkingModel) ?? [:]
                #expect(chat.captureGenerationControls().enableThinking == nil)
            }
        }
    }

    @Test("Save as default goes to the agent when it saves its own reasoning")
    func saveToAgentDefault() async throws {
        try await ChatHistoryTestStorage.run {
            try withCleanModelOptions([model]) {
                let agent = savedAgent()
                let target = try ChatReasoningDefault.save(.init(reasoningEffort: "high"), model: model, agentId: agent.id)
                #expect(target == .agent(agent.id))
                let saved = AgentStore.load(id: agent.id)?.generationSettings
                #expect(saved?.reasoningEffort == "high")
                #expect(saved?.enableThinking == nil)
                #expect(saved?.topK == 17 && saved?.speculativeDecoding == false)
                #expect(ModelOptionsStore.shared.storedExplicitOptions(for: model) == nil)
                #expect(session(for: agent).captureGenerationControls().reasoningEffort == "high")
                #expect(throws: (any Error).self) {
                    try ChatReasoningDefault.save(.init(speculativeDecoding: true), model: model, agentId: agent.id)
                }
            }
        }
    }

    @Test("model effort default validates against the model's offered efforts and replaces Thinking")
    func modelEffortDefaultValidation() throws {
        try withCleanModelOptions([effortModel]) {
            ModelOptionsStore.shared.saveOptions(["disableThinking": .bool(true)], for: effortModel)
            try ModelOptionsSnapshot.saveReasoningDefault(model: effortModel, enableThinking: nil, effort: "high")
            let stored = ModelOptionsStore.shared.storedExplicitOptions(for: effortModel)
            #expect(stored?["reasoningEffort"]?.stringValue == "high")
            #expect(stored?["disableThinking"] == nil)
            #expect(throws: ModelOptionsSnapshot.ApplyError.invalidValue) {
                try ModelOptionsSnapshot.saveReasoningDefault(model: effortModel, enableThinking: nil, effort: "xhigh")
            }
            #expect(ModelOptionsStore.shared.storedExplicitOptions(for: effortModel)?["reasoningEffort"]?.stringValue == "high")
        }
    }

    @Test("a saved model Thinking Off never cancels a conversation or agent effort")
    func higherLayerEffortShadowsSavedModelThinking() async throws {
        try await ChatHistoryTestStorage.run {
            try withCleanModelOptions([model]) {
                let stored: [String: ModelOptionValue] = ["disableThinking": .bool(true), "customFlag": .string("kept")]
                ModelOptionsStore.shared.saveOptions(stored, for: model)

                let chat = session(for: inheritingAgent("Conversation effort"))
                chat.activeModelOptions = stored
                #expect(chat.captureGenerationControls().enableThinking == false)
                chat.updateModelControls([key: .init(reasoningEffort: "high")])
                let controls = chat.captureGenerationControls()
                #expect(controls.enableThinking == nil)
                #expect(controls.reasoningEffort == "high")
                #expect(controls.modelOptions == ["customFlag": .string("kept")])
                #expect(controls.storedExplicitOptions == ["customFlag": .string("kept")])

                var request = ResponsesInferenceRequest(model: model, input: [])
                controls.apply(to: &request)
                #expect(request.generation.enableThinking == nil)
                #expect(request.generation.reasoningEffort == "high")
                #expect(request.context.modelOptions?["disableThinking"] == nil)

                let agentChat = session(for: savedAgent())
                agentChat.activeModelOptions = stored
                #expect(agentChat.captureGenerationControls().modelOptions?["disableThinking"] == nil)
                #expect(agentChat.captureGenerationControls().reasoningEffort == "low")
            }
        }
    }

    @Test("actual ChatSession.send forwards the conversation choice with saved sampling")
    func sendForwardsControls() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = savedAgent()
            let chat = session(for: agent)
            let engine = ConversationControlsCaptureEngine()
            chat.chatEngineFactory = { _ in engine }
            chat.updateModelControls([key: .init(reasoningEffort: "none", speculativeDecoding: true)])
            chat.send("Use this conversation's choices.")
            let deadline = ContinuousClock.now + .seconds(10)
            while await engine.request == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let request = try #require(await engine.request)
            #expect(request.inferenceContext.speculativeDecoding == true)
            #expect(request.reasoning_effort == "none")
            #expect(request.temperature == 0.23 && request.max_tokens == 321)
            #expect(request.top_p == 0.81 && request.top_k == 17)
            while chat.isStreaming, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!chat.isStreaming)
            #expect(AgentStore.load(id: agent.id)?.generationSettings == agent.generationSettings)
        }
    }

    // MARK: - Model switch translation

    @Test("a model switch carries Off into the new vocabulary and clears what the model lacks")
    func modelSwitchTranslatesSavedReasoning() async throws {
        try await ChatHistoryTestStorage.run {
            let cloudModel = "osaurus/deepseek-v4-1-flash-1017"
            let dsv41 = AgentGenerationReasoningChoices(
                efforts: .init(levels: ["instruct", "low", "medium", "high", "xhigh", "max"].map { .init(id: $0) },
                    defaultLevelId: "high"),
                supportsThinking: false)
            @MainActor func agent(_ name: String, model: String, _ settings: AgentGenerationSettings) -> Agent {
                let agent = Agent(name: name, defaultModel: model, generationSettings: settings,
                    autonomousExec: .init(enabled: false))
                AgentStore.save(agent)
                return agent
            }
            let thinkingOff = agent("ebuyer", model: cloudModel, .init(topK: 17, enableThinking: false))
            let effortNone = agent("browser", model: cloudModel, .init(reasoningEffort: "none"))
            let unsupported = agent("ultra", model: cloudModel, .init(reasoningEffort: "ultra"))
            let elsewhere = agent("local", model: model, .init(enableThinking: false))
            AgentManager.shared.refresh()

            let changed = AgentManager.shared.applyReasoningTranslation(using: dsv41, model: cloudModel)
            #expect(Set(changed) == [thinkingOff.id, effortNone.id, unsupported.id])
            #expect(AgentStore.load(id: thinkingOff.id)?.generationSettings == .init(topK: 17, reasoningEffort: "instruct"))
            #expect(AgentStore.load(id: effortNone.id)?.generationSettings == .init(reasoningEffort: "instruct"))
            #expect(AgentStore.load(id: unsupported.id)?.generationSettings == nil)
            #expect(AgentStore.load(id: elsewhere.id)?.generationSettings == .init(enableThinking: false))
            // Already-translated agents are left alone on the next pass.
            #expect(AgentManager.shared.applyReasoningTranslation(using: dsv41, model: cloudModel).isEmpty)
        }
    }
}

private actor ConversationControlsCaptureEngine: ChatEngineProtocol {
    private(set) var request: ChatCompletionRequest?
    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        self.request = request
        return AsyncThrowingStream { continuation in
            continuation.yield("ok")
            continuation.finish()
        }
    }
    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatModelControlsTests", code: 1)
    }
}
