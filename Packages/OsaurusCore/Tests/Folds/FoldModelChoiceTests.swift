//
//  FoldModelChoiceTests.swift
//
//  Folds wait while the chosen model's provider isn't connected, and are never
//  written by the model that stands in for it.
//

import Foundation
import Testing
import os

@testable import OsaurusCore

@MainActor
struct FoldModelChoiceTests {
    /// Read and closed from the scripted writer, so it is locked.
    private final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var isOpen: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    private func full() -> HomeConversation {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        while conversation.historyTokens < conversation.budget.historyTokens {
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
        return conversation
    }

    @Test
    func noPassRunsUntilTheModelMayFold() async throws {
        let writer = ScriptedFoldWriter()
        let conversation = full()
        let sent = FoldFixture.bytes(conversation.messages())
        let gate = Gate()
        let folds = BackgroundFold(conversation: conversation, pass: FoldPass(writer: writer, episodes: nil))
        folds.mayFold = { gate.isOpen }

        folds.turnEnded()
        #expect(!folds.isPreparing)
        #expect(await !folds.userAway())
        // Not even at the full budget, where the user would wait for one.
        #expect(await folds.messageArrived().isEmpty)
        #expect(await writer.requests.isEmpty)
        #expect(conversation.state.passes.isEmpty)
        #expect(FoldFixture.bytes(conversation.messages()) == sent)

        gate.isOpen = true
        folds.turnEnded()
        #expect(await folds.userAway())
        #expect(await !writer.requests.isEmpty)
        #expect(conversation.historyTokens <= conversation.budget.lowWaterTokens)
    }

    /// The history need not grow first, as it must after a real failure.
    @Test
    func aCallCutOffByALostProviderIsTriedAgainOnceItIsBack() async throws {
        let gate = Gate()
        gate.isOpen = true
        let writer = ScriptedFoldWriter { _, _ in
            gate.isOpen = false
            throw CoreModelError.modelUnavailable("cloud/model")
        }
        let folds = BackgroundFold(conversation: full(), pass: FoldPass(writer: writer, episodes: nil))
        folds.mayFold = { gate.isOpen }
        folds.turnEnded()
        await folds.settled()
        #expect(await writer.requests.count == 1)
        gate.isOpen = true
        folds.turnEnded()
        await folds.settled()
        #expect(await writer.requests.count == 2)
    }

    @Test
    func onlyTheChosenModelFolds() {
        let cloud = "cloud/model", other = "cloud/other", local = "local-model", foundation = FoldModelChoice.foundation
        func may(_ model: String, _ choice: FoldModelChoice, connected: Bool = true) -> Bool {
            choice.mayFold(with: model, isOnDevice: model == local) { connected || !$0.hasPrefix("cloud/") }
        }
        let preferred = FoldModelChoice(preferred: cloud)
        #expect(may(cloud, preferred))
        #expect(!may(cloud, preferred, connected: false))
        #expect(!may(foundation, preferred, connected: false))
        #expect(!may(local, preferred, connected: false))
        #expect(!may(foundation, FoldModelChoice(picked: cloud, preferred: other), connected: false))

        // A chat saved while a stand-in answered still waits for its provider.
        #expect(!may(foundation, FoldModelChoice(preferred: cloud, saved: foundation), connected: false))
        #expect(!may(foundation, FoldModelChoice(preferred: cloud, saved: foundation)))
        #expect(!may(local, FoldModelChoice(preferred: cloud, saved: local), connected: false))

        // Chosen on purpose, a model folds wherever it runs.
        #expect(may(foundation, FoldModelChoice(picked: foundation, preferred: cloud), connected: false))
        #expect(may(local, FoldModelChoice(preferred: local), connected: false))
        #expect(may(other, FoldModelChoice(preferred: cloud, saved: other)))

        // Nothing was ever chosen: the picker's own choice folds, but not Foundation.
        #expect(may(cloud, FoldModelChoice()))
        #expect(!may(foundation, FoldModelChoice()))
    }

    @Test
    func aChatWaitsWhileItsProviderIsNotConnected() async throws {
        try await ChatHistoryTestStorage.run {
            try await RemoteProviderTestLock.shared.run {
                let lease = await acquireSubagentStoreSandbox("fold-model")
                defer { lease.release() }
                let cloud = "fold-model-test/m"
                DefaultAgentConfigurationStore.save(.init(defaultModel: cloud))
                DefaultAgentConfigurationStore.resetCacheForTests()
                AgentManager.shared.refresh()
                let session = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId).session
                defer { session.stop() }
                let manager = RemoteProviderManager.shared
                let provider = RemoteProvider(name: "fold-model-test", host: "fold.example.invalid")
                _ = manager._testInstallConnectedProvider(provider, discoveredModels: ["m"], installService: true)
                defer { manager._testRemoveProviders(ids: [provider.id]) }
                #expect(session.mayFold(with: cloud))

                manager._testRemoveProviders(ids: [provider.id])
                session.applyPickerItems([.foundation()])
                #expect(session.selectedModel == FoldModelChoice.foundation)
                #expect(!session.mayFold(with: cloud))
                #expect(!session.mayFold(with: FoldModelChoice.foundation))
            }
        }
    }
}
