//
//  AgentLockedComposerOptionsTests.swift
//  OsaurusCoreTests
//
//  An agent locked to its model keeps that model's options (reasoning
//  effort, Thinking) adjustable from the composer, while the model itself
//  stays out of reach. A remote agent's chip stays a fixed label.
//

import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct AgentLockedComposerOptionsTests {
    private let model = "fixture-org/locked-fixture-model"
    private var key: String { ChatModelControls.key(for: model) }

    /// A locked agent that saves its own reasoning ("low"), so the chat's
    /// choice has to win over it the same way it does for an unlocked agent.
    private func lockedAgent() -> Agent {
        var agent = Agent(
            name: "Locked composer options \(UUID().uuidString)",
            temperature: 0.23,
            generationSettings: .init(topK: 17, reasoningEffort: "low"),
            autonomousExec: .init(enabled: false))
        agent.defaultModel = model
        agent.modelLocked = true
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    private var fixtureItems: [ModelPickerItem] {
        [
            ModelPickerItem(id: "fixture-org/other-model", displayName: "Other", source: .local),
            ModelPickerItem(id: model, displayName: "Locked", source: .local),
        ]
    }

    /// Runs `body`, then puts back the shared picker cache `lockedSession` seeds.
    private func withFixtureModels<T>(_ body: () async throws -> T) async rethrows -> T {
        let cache = ModelPickerItemCache.shared
        let previous = cache.items
        defer { cache._setItemsForTesting(previous) }
        return try await body()
    }

    private func lockedSession(for agent: Agent) async -> ChatSession {
        let session = ChatSession()
        session.agentId = agent.id
        // A new session rebuilds the shared picker list; let that finish, then
        // add the fixture models so a late rebuild cannot drop the locked model
        // (which would make it unavailable and refuse the send).
        await session.refreshPickerItems()
        let cache = ModelPickerItemCache.shared
        cache._setItemsForTesting(cache.items.filter { item in !fixtureItems.contains { $0.id == item.id } }
            + fixtureItems)
        for _ in 0 ..< 3 { await Task.yield() }
        session.applyPickerItems(cache.items)
        // The lock's own path selects the locked model.
        session.applyAgentDefaultModelForDispatch()
        return session
    }

    // MARK: - Effort from the composer

    @Test("agent-locked chat: effort from the composer reaches the chat's controls and the next request")
    func lockedChatEffortReachesRequest() async throws {
        try await ChatHistoryTestStorage.run { try await withFixtureModels {
            let agent = lockedAgent()
            #expect(AgentManager.shared.lockedModel(for: agent.id) == model)
            let chat = await lockedSession(for: agent)
            #expect(chat.selectedModel == model)
            #expect(chat.captureGenerationControls().reasoningEffort == "low")

            // The options card's effort row writes through the composer's
            // `modelControls` binding, which ChatView routes to the session.
            let updated = try #require(FloatingInputCard.updatedModelControls(
                chat.modelControls, model: chat.selectedModel, isRemoteAgentRun: false
            ) { $0.chooseReasoningEffort("high") })
            chat.updateModelControls(updated)

            #expect(chat.modelControls[key] == ChatModelControls(reasoningEffort: "high"))
            #expect(chat.captureGenerationControls().reasoningEffort == "high")
            #expect(chat.selectedModel == model)
            // A per-chat choice never rewrites the agent's saved reasoning or model.
            #expect(AgentStore.load(id: agent.id)?.generationSettings?.reasoningEffort == "low")
            #expect(AgentStore.load(id: agent.id)?.defaultModel == model)

            #expect(chat.lockedModelUnavailable == nil)
            let engine = LockedComposerCaptureEngine()
            chat.chatEngineFactory = { _ in engine }
            chat.send("Use this chat's effort.")
            let deadline = ContinuousClock.now + .seconds(10)
            while await engine.request == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let request = try #require(await engine.request)
            #expect(request.model == model)
            #expect(request.reasoning_effort == "high")
            #expect(request.temperature == 0.23 && request.top_k == 17)
            while chat.isStreaming, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!chat.isStreaming)

            // Reset from the card inherits the agent's saved effort again.
            let reset = try #require(FloatingInputCard.updatedModelControls(
                chat.modelControls, model: chat.selectedModel, isRemoteAgentRun: false
            ) { $0.chooseReasoningEffort(nil) })
            chat.updateModelControls(reset)
            #expect(chat.modelControls[key] == nil)
            #expect(chat.captureGenerationControls().reasoningEffort == "low")
            _ = await AgentManager.shared.delete(id: agent.id)
        } }
    }

    @Test("a Thinking choice and an effort replace each other in the chat's controls")
    func thinkingAndEffortReplaceEachOther() throws {
        let thinking = try #require(FloatingInputCard.updatedModelControls(
            [key: .init(reasoningEffort: "high", speculativeDecoding: true)], model: model, isRemoteAgentRun: false
        ) { $0.chooseThinking(false) })
        #expect(thinking[key] == ChatModelControls(enableThinking: false, speculativeDecoding: true))
        let effort = try #require(FloatingInputCard.updatedModelControls(
            thinking, model: model, isRemoteAgentRun: false
        ) { $0.chooseReasoningEffort("low") })
        #expect(effort[key] == ChatModelControls(reasoningEffort: "low", speculativeDecoding: true))
        // A remote agent's options are its owner's: no chat-side write.
        #expect(FloatingInputCard.updatedModelControls(
            [:], model: model, isRemoteAgentRun: true) { $0.chooseReasoningEffort("high") } == nil)
    }

    // MARK: - The model stays locked

    @Test("agent-locked chat: no composer path changes the model")
    func lockedChatModelCannotChange() async throws {
        // `/model` and a lesson's Show Me refuse with the "Model Locked" toast,
        // and `openModelPicker` refuses on the same rule.
        #expect(FloatingInputCard.modelPickerRequestOutcome(for: .agentLocked) == .refusedAgentLocked)
        #expect(FloatingInputCard.modelPickerRequestOutcome(for: .remoteAgent) == .refusedRemoteAgent)
        #expect(FloatingInputCard.modelPickerRequestOutcome(for: nil) == .open)

        // No runtime columns while pinned.
        #expect(!FloatingInputCard.offersHarnessRuntimes(isRemoteAgentRun: false, pin: .agentLocked))
        #expect(!FloatingInputCard.offersHarnessRuntimes(isRemoteAgentRun: true, pin: .remoteAgent))
        #expect(FloatingInputCard.offersHarnessRuntimes(isRemoteAgentRun: false, pin: nil))

        // The chip's card lists no providers or models, and its selection is
        // a constant: a write through it cannot move the chat.
        var card = ChatModelPickerCard.modelOptions(model: model, optionsControl: nil, onSizeChange: { _ in })
        #expect(card.optionsOnly)
        #expect(card.providers.isEmpty)
        card.selectedModel = "fixture-org/other-model"
        #expect(card.selectedModel == model)

        // The session itself also keeps the locked model.
        try await ChatHistoryTestStorage.run { await withFixtureModels {
            let agent = lockedAgent()
            let chat = await lockedSession(for: agent)
            #expect(chat.selectedModel == model)
            #expect(chat.pinModelForRun("fixture-org/other-model") == false)
            #expect(chat.selectedModel == model)
            _ = await AgentManager.shared.delete(id: agent.id)
        } }
    }

    // MARK: - Which pinned chips open options

    @Test("only an agent-locked chat whose model can run opens the options card")
    func pinnedChipInteractivity() {
        #expect(FloatingInputCard.pinnedChipOffersModelOptions(
            pin: .agentLocked, isPinnedModelUnavailable: false, hasOptions: true))
        // A locked model that cannot run offers nothing to adjust.
        #expect(!FloatingInputCard.pinnedChipOffersModelOptions(
            pin: .agentLocked, isPinnedModelUnavailable: true, hasOptions: true))
        #expect(!FloatingInputCard.pinnedChipOffersModelOptions(
            pin: .agentLocked, isPinnedModelUnavailable: false, hasOptions: false))
        #expect(!FloatingInputCard.pinnedChipOffersModelOptions(
            pin: nil, isPinnedModelUnavailable: false, hasOptions: true))
    }

    @Test("remote-agent chat: the chip stays non-interactive")
    func remoteAgentChipStaysStatic() {
        for unavailable in [false, true] {
            for hasOptions in [false, true] {
                #expect(!FloatingInputCard.pinnedChipOffersModelOptions(
                    pin: .remoteAgent, isPinnedModelUnavailable: unavailable, hasOptions: hasOptions))
            }
        }
    }

    @Test("the options card shows the same option rows as the full picker")
    func optionsCardReusesPickerRows() throws {
        let effort = ModelOptionDefinition(id: "reasoningEffort", label: "Reasoning Effort",
            kind: .segmented([.init(id: "low", label: "Low"), .init(id: "high", label: "High")]))
        let control = ModelPickerOptionsControl(capabilities: nil, options: [effort],
            values: ["reasoningEffort": .string("high")], defaults: ["reasoningEffort": .string("low")],
            onChange: { _, _ in })
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: model, control: control))
        #expect(snapshot.sections.map(\.id) == ["reasoningEffort"])
        let size = ChatModelPickerCard.modelOptionsSize(model: model, optionsControl: control)
        #expect(size.width > 0 && size.height > 0)
        #expect(ChatModelPickerCard.modelOptionsSize(model: model, optionsControl: nil).height
            < size.height)
    }
}

private actor LockedComposerCaptureEngine: ChatEngineProtocol {
    private(set) var request: ChatCompletionRequest?
    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        self.request = request
        return AsyncThrowingStream { continuation in
            continuation.yield("ok")
            continuation.finish()
        }
    }
    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "AgentLockedComposerOptionsTests", code: 1)
    }
}
