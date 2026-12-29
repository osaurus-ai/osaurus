//
//  ChatSessionDispatchModelTests.swift
//  osaurusTests
//
//  Pins the model contract for headless dispatched runs (channel /
//  schedule / HTTP / plugin): each dispatch follows the agent's CURRENT
//  default model, overriding the model persisted on a reattached
//  conversation session. The persisted model is only a fallback when the
//  agent's default isn't available in the picker, and window chats
//  (`source == .chat`) are not overridden — a manual pick must survive —
//  except for a run another device asked this Mac for.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatSessionDispatchModelTests {

    private func localItem(_ id: String) -> ModelPickerItem {
        ModelPickerItem(id: id, displayName: id, source: .local)
    }

    /// Agent with a configured default model. Callers must run `cleanup`.
    /// An agent whose chats choose their model, last used on `defaultModel`.
    private func makeAgent(defaultModel: String) -> (agent: Agent, cleanup: () async -> Void) {
        let agent = Agent(
            name: "Dispatch Model Test Agent \(UUID().uuidString)",
            autonomousExec: AutonomousExecConfig(enabled: false)
        )
        AgentManager.shared.add(agent)
        AgentManager.shared.updateLastUsedModel(for: agent.id, model: defaultModel)
        return (agent, { _ = await AgentManager.shared.delete(id: agent.id) })
    }

    /// Drain the session's initial `ModelPickerItemCache.$items` snapshot
    /// application (queued as a main-actor task at init) so it can't clobber
    /// the items a test applies afterwards.
    private func drainInitialCacheSnapshot() async {
        for _ in 0 ..< 3 { await Task.yield() }
    }

    /// Mirror `ExecutionContext`'s reattach flow: picker items load first,
    /// then the persisted conversation (with its saved model) is restored.
    private func makeReattachedSession(
        agentId: UUID,
        source: SessionSource,
        persistedModel: String,
        items: [ModelPickerItem]
    ) async -> ChatSession {
        let session = ChatSession()
        session.agentId = agentId
        await drainInitialCacheSnapshot()
        session.applyPickerItems(items)
        session.load(
            from: ChatSessionData(
                selectedModel: persistedModel,
                agentId: agentId,
                source: source
            )
        )
        return session
    }

    /// A channel conversation that persisted an older model switches to the
    /// agent's current default on the next dispatch.
    @Test func channelDispatchAdoptsAgentCurrentDefault() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/new-default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .channel,
            persistedModel: "mlx-test/old-model",
            items: [localItem("mlx-test/old-model"), localItem("mlx-test/new-default")]
        )
        #expect(session.selectedModel == "mlx-test/old-model")

        session.applyAgentDefaultModelForDispatch()

        #expect(session.selectedModel == "mlx-test/new-default")
        await cleanup()
    }

    /// When the agent's default isn't in the picker (remote catalog still
    /// loading, model uninstalled), the persisted conversation model stays —
    /// the override must never leave the session without a usable model.
    @Test func unavailableAgentDefaultKeepsPersistedModel() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/uninstalled-default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .channel,
            persistedModel: "mlx-test/old-model",
            items: [localItem("mlx-test/old-model")]
        )

        session.applyAgentDefaultModelForDispatch()

        #expect(session.selectedModel == "mlx-test/old-model")
        await cleanup()
    }

    /// Window chats are exempt: a user's manual model pick in an open chat
    /// must not be snapped back to the agent default.
    @Test func windowChatSelectionIsNeverOverridden() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/new-default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/manual-pick",
            items: [localItem("mlx-test/manual-pick"), localItem("mlx-test/new-default")]
        )

        session.applyAgentDefaultModelForDispatch()

        #expect(session.selectedModel == "mlx-test/manual-pick")
        await cleanup()
    }

    /// A chat another device asked this Mac to run is a window chat there,
    /// and the model it saved is that device's pick. The run here uses the
    /// agent's model.
    @Test func hostedRunUsesTheAgentsModelInAWindowChat() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/new-default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "foundation",
            items: [localItem("foundation"), localItem("mlx-test/new-default")]
        )

        session.applyAgentDefaultModelForDispatch(inWindowChat: true)

        #expect(session.selectedModel == "mlx-test/new-default")
        await cleanup()
    }

    /// Non-channel headless sources (schedules, HTTP dispatch) get the same
    /// agent-default-wins behavior.
    @Test func scheduleDispatchAdoptsAgentCurrentDefault() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/new-default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .schedule,
            persistedModel: "mlx-test/old-model",
            items: [localItem("mlx-test/old-model"), localItem("mlx-test/new-default")]
        )

        session.applyAgentDefaultModelForDispatch()

        #expect(session.selectedModel == "mlx-test/new-default")
        await cleanup()
    }

    /// Restored tabs hydrate before the asynchronous catalog is ready.
    private func makeSessionBeforeCatalog(agentId: UUID, source: SessionSource = .chat) async -> ChatSession {
        let session = ChatSession()
        session.agentId = agentId
        await drainInitialCacheSnapshot()
        session.applyPickerItems([])
        session.load(from: ChatSessionData(selectedModel: "mlx-test/saved", agentId: agentId, source: source))
        return session
    }

    @Test func restoredWindowModelSurvivesLateCatalogAndLaterDiscovery() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.applyPickerItems([localItem("mlx-test/default")])
        #expect(session.selectedModel == "mlx-test/default")
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        #expect(session.selectedModel == "mlx-test/saved")
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/saved"), localItem("mlx-test/other"),
        ])
        #expect(session.selectedModel == "mlx-test/saved")
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "mlx-test/default")
        await cleanup()
    }

    @Test func restoredWindowMediaModelSurvivesLateMediaCatalog() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.applyPickerItems([localItem("mlx-test/default")])
        #expect(session.selectedModel == "mlx-test/default")
        let image = ModelPickerItem(
            id: "mlx-test/saved",
            displayName: "Saved Image Model",
            source: .imageGeneration,
            imageCapabilities: ImageModelCapabilities(textToImage: true),
            imageReady: true
        )
        session.applyPickerItems([localItem("mlx-test/default"), image])
        #expect(session.selectedModel == image.id)
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "mlx-test/default")
        await cleanup()
    }

    @Test func restoredAvailableWindowModelSurvivesCatalogExpansion() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/saved",
            items: [localItem("mlx-test/default"), localItem("mlx-test/saved")]
        )
        #expect(session.selectedModel == "mlx-test/saved")
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/saved"), localItem("mlx-test/other"),
        ])
        #expect(session.selectedModel == "mlx-test/saved")
        await cleanup()
    }

    @Test func manualReplacementBeforeSavedModelArrivesWins() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/manual")])
        session.selectedModel = "mlx-test/manual"
        AgentManager.shared.updateLastUsedModel(for: agent.id, model: "mlx-test/default")
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/manual"), localItem("mlx-test/saved"),
        ])
        #expect(session.selectedModel == "mlx-test/manual")
        // Once the manual model is unavailable, do not revive the older saved choice.
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }

    @Test func unavailableSavedModelUsesAgentDefaultWithoutRewritingIt() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.applyPickerItems([localItem("mlx-test/default")])
        #expect(session.selectedModel == "mlx-test/default")
        #expect(AgentManager.shared.effectiveModel(for: agent.id) == "mlx-test/default")
        await cleanup()
    }

    @Test func resetDiscardsPendingRestoredWindowChoice() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.reset()
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }

    @Test func loadingAnotherConversationReplacesPendingRestoredChoice() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.load(from: ChatSessionData(selectedModel: "mlx-test/second", agentId: agent.id, source: .chat))
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/saved"), localItem("mlx-test/second"),
        ])
        #expect(session.selectedModel == "mlx-test/second")
        await cleanup()
    }

    @Test func lateCatalogHeadlessDispatchStillUsesCurrentDefault() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id, source: .channel)
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        session.applyAgentDefaultModelForDispatch()
        #expect(session.selectedModel == "mlx-test/default")
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/saved"), localItem("mlx-test/other"),
        ])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }

    @Test func newWindowChatStillFollowsAgentDefault() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = ChatSession()
        session.agentId = agent.id
        await drainInitialCacheSnapshot()
        session.applyPickerItems([localItem("mlx-test/saved"), localItem("mlx-test/default")])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }

    @Test func restoredWindowConvertedToHeadlessKeepsDispatchDefaultOnRefresh() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        #expect(session.selectedModel == "mlx-test/saved")
        session.source = .channel
        session.applyAgentDefaultModelForDispatch()
        session.applyPickerItems([
            localItem("mlx-test/default"), localItem("mlx-test/saved"), localItem("mlx-test/other"),
        ])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }

    // MARK: - Model lock

    private func makeLockedAgent(defaultModel: String) -> (agent: Agent, cleanup: () async -> Void) {
        let made = makeAgent(defaultModel: defaultModel)
        AgentManager.shared.updateDefaultModel(for: made.agent.id, model: defaultModel)
        return made
    }

    /// A locked agent's window chat ignores the model the conversation saved.
    @Test func lockedWindowChatIgnoresSavedModel() async {
        let (agent, cleanup) = makeLockedAgent(defaultModel: "mlx-test/locked")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/manual-pick",
            items: [localItem("mlx-test/manual-pick"), localItem("mlx-test/locked")]
        )
        #expect(session.selectedModel == "mlx-test/locked")
        session.applyPickerItems([
            localItem("mlx-test/manual-pick"), localItem("mlx-test/locked"), localItem("mlx-test/other"),
        ])
        #expect(session.selectedModel == "mlx-test/locked")
        await cleanup()
    }

    /// A missing locked model stays selected instead of falling back to the
    /// saved model or the first chat-capable one.
    @Test func lockedModelMissingFromPickerNeverFallsBack() async {
        let (agent, cleanup) = makeLockedAgent(defaultModel: "mlx-test/gone")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .channel,
            persistedModel: "mlx-test/old-model",
            items: [localItem("mlx-test/old-model"), localItem("mlx-test/other")]
        )
        #expect(session.selectedModel == "mlx-test/gone")
        session.applyAgentDefaultModelForDispatch()
        #expect(session.selectedModel == "mlx-test/gone")
        #expect(session.pinModelForRun("mlx-test/other") == false)
        #expect(session.selectedModel == "mlx-test/gone")
        await cleanup()
    }

    /// Window chats normally keep a manual pick on dispatch; a locked agent's
    /// do not.
    @Test func lockedWindowChatDispatchUsesLockedModel() async {
        let (agent, cleanup) = makeLockedAgent(defaultModel: "mlx-test/locked")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/manual-pick",
            items: [localItem("mlx-test/manual-pick"), localItem("mlx-test/locked")]
        )
        session.selectedModel = "mlx-test/manual-pick"
        session.applyAgentDefaultModelForDispatch()
        #expect(session.selectedModel == "mlx-test/locked")
        await cleanup()
    }

    /// A pick on a locked agent never rewrites its saved model.
    @Test func selectionOnLockedAgentDoesNotPersist() async {
        let (agent, cleanup) = makeLockedAgent(defaultModel: "mlx-test/locked")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/locked",
            items: [localItem("mlx-test/other"), localItem("mlx-test/locked")]
        )
        session.selectedModel = "mlx-test/other"
        for _ in 0 ..< 3 { await Task.yield() }
        #expect(AgentManager.shared.agent(for: agent.id)?.defaultModel == "mlx-test/locked")
        await cleanup()
    }

    /// A pick in an unlocked agent's chat is remembered for new chats and
    /// never becomes the agent's set model, which would lock every other chat.
    @Test func selectionOnUnlockedAgentIsRememberedNotSet() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/before")
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/before",
            items: [localItem("mlx-test/other"), localItem("mlx-test/before")]
        )
        session.selectedModel = "mlx-test/other"
        for _ in 0 ..< 3 { await Task.yield() }
        #expect(AgentManager.shared.agent(for: agent.id)?.defaultModel == nil)
        #expect(AgentManager.shared.agent(for: agent.id)?.lastUsedModel == "mlx-test/other")
        await cleanup()
    }

    /// Clearing the set model restores the usual window-chat behavior.
    @Test func unlockedAgentKeepsWindowChatPick() async {
        let (agent, cleanup) = makeLockedAgent(defaultModel: "mlx-test/locked")
        AgentManager.shared.updateDefaultModel(for: agent.id, model: nil)
        let session = await makeReattachedSession(
            agentId: agent.id,
            source: .chat,
            persistedModel: "mlx-test/manual-pick",
            items: [localItem("mlx-test/manual-pick"), localItem("mlx-test/locked")]
        )
        #expect(session.selectedModel == "mlx-test/manual-pick")
        await cleanup()
    }

    @Test func loadingUnpinnedConversationClearsPreviousRestoredChoice() async {
        let (agent, cleanup) = makeAgent(defaultModel: "mlx-test/default")
        let session = await makeSessionBeforeCatalog(agentId: agent.id)
        session.load(from: ChatSessionData(selectedModel: nil, agentId: agent.id, source: .chat))
        session.applyPickerItems([localItem("mlx-test/default"), localItem("mlx-test/saved")])
        #expect(session.selectedModel == "mlx-test/default")
        await cleanup()
    }
}
