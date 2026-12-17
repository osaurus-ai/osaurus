import Foundation
import Testing
@preconcurrency import MLXLMCommon

@testable import OsaurusCore

struct AgentSpeculationSettingsTests {
    @Test("agent preference is nullable, lossless, and part of the frozen turn")
    func persistenceAndSnapshots() throws {
        #expect(try JSONDecoder().decode(AgentGenerationSettings.self, from: Data("{}".utf8)).speculativeDecoding == nil)
        for value: Bool? in [nil, false, true] {
            let settings = AgentGenerationSettings(speculativeDecoding: value)
            #expect(settings.isEmpty == (value == nil))
            let draft = AgentGenerationDraft(settings: settings)
            #expect(draft.overrideCount == (value == nil ? 0 : 1))
            #expect(try draft.validated().settings?.speculativeDecoding == value)
            var controls = ChatTurnGenerationControls.capture(activeModelOptions: [:])
            controls.agentSettings = settings
            let frozen = try JSONDecoder().decode(ChatTurnGenerationControls.self, from: JSONEncoder().encode(controls))
            #expect(frozen.agentSettings?.speculativeDecoding == value)
            for _ in 0..<3 {
                var request = ResponsesInferenceRequest(model: "fixture", input: [])
                frozen.apply(to: &request)
                #expect(request.context.speculativeDecoding == value)
                let chat = request.chatCompletionsCompatibilityRequest()
                #expect(ResponsesInferenceRequest(chatCompletion: chat).context.speculativeDecoding == value)
                let wire = String(decoding: try JSONEncoder().encode(chat), as: UTF8.self)
                #expect(!wire.contains("speculativeDecoding"))
                #expect(!wire.contains("speculative_decoding"))
            }
        }
    }

    @Test("chat readout projects the same explicit reasoning as the frozen request")
    func reasoningReadout() {
        let model = "allosaurus-v0.1-125b-a6b-jangh2"
        let inherited: [String: ModelOptionValue] = ["reasoningEffort": .string("xhigh"), "unrelated": .bool(true)]
        var controls = ChatTurnGenerationControls.capture(activeModelOptions: inherited)
        #expect(controls.reasoningOptions(for: model) == inherited)
        controls.agentSettings = .init(reasoningEffort: "low")
        #expect(controls.reasoningOptions(for: model)["reasoningEffort"] == .string("low"))
        controls.overrides.reasoningEffort = "medium"
        #expect(controls.reasoningOptions(for: model)["reasoningEffort"] == .string("medium"))
        controls.agentSettings = .init(enableThinking: false, templateKwargs: ["thinking": .bool(true)])
        controls.overrides = .init()
        #expect(controls.reasoningOptions(for: model)["disableThinking"] == .bool(true))
        controls.agentSettings = .init(templateKwargs: ["thinking": .bool(true)])
        #expect(controls.reasoningOptions(for: model)["disableThinking"] == .bool(false))
        controls = .capture(activeModelOptions: [:])
        controls.agentSettings = .init(templateKwargs: ["reasoning_effort": .string(" high ")])
        #expect(controls.reasoningOptions(for: model)["reasoningEffort"] == .string("high"))
        var request = ResponsesInferenceRequest(model: model, input: [])
        controls.apply(to: &request)
        #expect(controls.reasoningOptions(for: model) == AgentReasoningPolicy.applyingExplicitReasoning(
            request.generation, to: request.context.modelOptions ?? [:], modelID: model))
        #expect(inherited["reasoningEffort"] == .string("xhigh"))
    }

    @Test("On is adaptive; Off and inheritance do not mutate the original Server snapshot")
    func resolvesWithoutGlobalWrites() {
        var server = VMLXServerMTPSettings()
        server.mode = .off
        server.explicitDepth = 3
        server.draftTokenLimit = 2
        server.dflash2BlockSize = 8
        server.dflash2DrafterPath = "/fixture/drafter"
        let adaptive = AgentSpeculationPolicy.resolve(true, inheriting: server)
        #expect(adaptive.mode == .auto)
        #expect(adaptive.explicitDepth == nil)
        #expect(adaptive.draftTokenLimit == nil)
        #expect(adaptive.dflash2BlockSize == nil)
        #expect(adaptive.dflash2DrafterPath == server.dflash2DrafterPath)
        #expect(adaptive.keepDraftCacheSeparate == server.keepDraftCacheSeparate)
        #expect(adaptive.acceptedTokensOnlyEnterBaseCache == server.acceptedTokensOnlyEnterBaseCache)
        #expect(server.mode == .off)
        #expect(server.explicitDepth == 3)
        #expect(AgentSpeculationPolicy.resolve(nil, inheriting: server) == server)
        let off = AgentSpeculationPolicy.resolve(false, inheriting: adaptive)
        #expect(off.mode == .off)
        #expect(AgentSpeculationPolicy.resolve(nil, inheriting: adaptive) == adaptive)
        #expect(AgentSpeculationPolicy.resolve(true, inheriting: off) == adaptive)
        var generation = VMLXServerGenerationDefaults()
        generation.temperature = 0.37
        generation.topP = 0.83
        let snapshot = RuntimeConfig(generation: generation, concurrency: .init(), mtp: server)
        let request = snapshot.resolvingSpeculation(true)
        #expect(request.mtp == adaptive)
        #expect(request.generation == snapshot.generation)
        #expect(request.concurrency == snapshot.concurrency)
        #expect(snapshot.mtp == server)
    }

    @Test("per-agent keepCacheInRAM is nullable, host-only, and overrides pagedKV without mutating Server defaults")
    func keepCacheInRAMPersistenceAndResolution() throws {
        #expect(try JSONDecoder().decode(AgentGenerationSettings.self, from: Data("{}".utf8)).keepCacheInRAM == nil)
        for value: Bool? in [nil, false, true] {
            let settings = AgentGenerationSettings(keepCacheInRAM: value)
            #expect(settings.isEmpty == (value == nil))
            let draft = AgentGenerationDraft(settings: settings)
            #expect(draft.overrideCount == (value == nil ? 0 : 1))
            #expect(try draft.validated().settings?.keepCacheInRAM == value)
            var controls = ChatTurnGenerationControls.capture(activeModelOptions: [:])
            controls.agentSettings = settings
            let frozen = try JSONDecoder().decode(ChatTurnGenerationControls.self, from: JSONEncoder().encode(controls))
            #expect(frozen.agentSettings?.keepCacheInRAM == value)
            var request = ResponsesInferenceRequest(model: "fixture", input: [])
            frozen.apply(to: &request)
            #expect(request.context.keepCacheInRAM == value)
            let chat = request.chatCompletionsCompatibilityRequest()
            #expect(ResponsesInferenceRequest(chatCompletion: chat).context.keepCacheInRAM == value)
            let wire = String(decoding: try JSONEncoder().encode(chat), as: UTF8.self)
            #expect(!wire.contains("keepCacheInRAM"))
            #expect(!wire.contains("keep_cache_in_ram"))
        }

        // Default server settings keep pagedKV off; per-agent On enables paged RAM without mutating server snapshot.
        var server = VMLXServerRuntimeSettings()
        server.cache.pagedKV.enabled = false
        let inherited = ModelRuntime.effectiveCacheSettings(inheriting: server, keepCacheInRAM: nil)
        #expect(inherited.cache.pagedKV.enabled == false)
        #expect(ModelRuntime.keepCacheInRAMResidentByteBudget(for: inherited) == 0)
        let ramEnabled = ModelRuntime.effectiveCacheSettings(inheriting: server, keepCacheInRAM: true)
        #expect(ramEnabled.cache.pagedKV.enabled == true)
        #expect(ramEnabled.cache.prefix.enabled == true)
        #expect(ModelRuntime.keepCacheInRAMResidentByteBudget(for: ramEnabled) >= 512 * 1_048_576)
        #expect(server.cache.pagedKV.enabled == false)
        let ssdForced = ModelRuntime.effectiveCacheSettings(inheriting: ramEnabled, keepCacheInRAM: false)
        #expect(ssdForced.cache.pagedKV.enabled == false)
        #expect(ModelRuntime.keepCacheInRAMResidentByteBudget(for: ssdForced) == 0)

        // Clash matrix: Server prefix=false + pagedKV=true still upgrades to prefix=true when agent requests RAM.
        var prefixOffServer = VMLXServerRuntimeSettings()
        prefixOffServer.cache.prefix.enabled = false
        prefixOffServer.cache.pagedKV.enabled = true
        let upgraded = ModelRuntime.effectiveCacheSettings(inheriting: prefixOffServer, keepCacheInRAM: true)
        #expect(upgraded.cache.prefix.enabled == true)
        #expect(upgraded.cache.pagedKV.enabled == true)
        #expect(ModelRuntime.keepCacheInRAMResidentByteBudget(for: upgraded) >= 512 * 1_048_576)

        // Resident coordinator swap must tear down stale BatchEngine before installing new coordinator.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runtimeSrc = try String(contentsOf: root.appendingPathComponent("Services/ModelRuntime.swift"), encoding: .utf8)
        let shutdownRange = try #require(
            runtimeSrc.range(of: "await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)\n                    await Self.installCacheCoordinator(on: resident, keepCacheInRAM: keepCacheInRAM)")
        )
        #expect(!shutdownRange.isEmpty)
        #expect(runtimeSrc.contains("existing.cacheSettings?.prefix.enabled != desiredCache.prefix.enabled"))
        #expect(runtimeSrc.contains("existing.cacheSettings?.liveKVCodec != desiredCache.liveKVCodec"))
        #expect(runtimeSrc.contains("pagedRAMEnabled: $0.usePagedCache || $0.residentEntryBytes > 0"))
        #expect(ModelRuntime.shouldReconfigureResidentCache(intent: .background, keepCacheInRAM: nil) == false)
        #expect(ModelRuntime.shouldReconfigureResidentCache(intent: .background, keepCacheInRAM: true) == true)
        #expect(ModelRuntime.shouldReconfigureResidentCache(intent: .interactive, keepCacheInRAM: nil) == true)
        #expect(ModelRuntime.shouldReconfigureResidentCache(intent: .interactive, keepCacheInRAM: false) == true)

        let agentsViewSrc = try String(contentsOf: root.appendingPathComponent("Views/Agent/AgentsView.swift"), encoding: .utf8)
        #expect(agentsViewSrc.contains("saveAgent(generationValues: values)\n                }\n                .id(agent.id)"))

        let editorSrc = try String(contentsOf: root.appendingPathComponent("Views/Agent/AgentGenerationSettingsEditor.swift"), encoding: .utf8)
        #expect(editorSrc.contains("if isLocalTarget || modelID == nil || draft.keepCacheInRAM != \"inherit\""))
        #expect(editorSrc.contains("if modelID != nil && !isLocalTarget && draft.keepCacheInRAM != \"inherit\""))
    }

    @Test("HTTP /agents/{id}/run and PluginHostContext apply saved agent generationSettings while preserving explicit request overrides")
    func agentRunAndPluginApplySavedGenerationDefaults() throws {
        let saved = AgentGenerationSettings(
            topP: 0.85,
            topK: 42,
            minP: 0.05,
            repetitionPenalty: 1.15,
            frequencyPenalty: 0.2,
            presencePenalty: 0.1,
            seed: 99,
            stop: ["END_AGENT"],
            enableThinking: false,
            reasoningEffort: "low",
            templateKwargs: ["a": JSONValue.string("from_agent"), "b": JSONValue.bool(true)],
            speculativeDecoding: true,
            keepCacheInRAM: true
        )

        // Omitted request fields inherit every agent override.
        let bareChat = try JSONDecoder().decode(
            ChatCompletionRequest.self,
            from: Data(#"{"model":"fixture-local","messages":[{"role":"user","content":"hi"}]}"#.utf8)
        )
        var bareReq = ResponsesInferenceRequest(chatCompletion: bareChat)
        HTTPHandler.applyAgentGenerationDefaults(saved, request: bareChat, to: &bareReq)
        #expect(bareReq.generation.topP == 0.85)
        #expect(bareReq.generation.topK == 42)
        #expect(bareReq.generation.minP == 0.05)
        #expect(bareReq.generation.repetitionPenalty == 1.15)
        #expect(bareReq.generation.frequencyPenalty == 0.2)
        #expect(bareReq.generation.presencePenalty == 0.1)
        #expect(bareReq.generation.seed == 99)
        #expect(bareReq.generation.stop == ["END_AGENT"])
        #expect(bareReq.generation.enableThinking == false)
        #expect(bareReq.generation.reasoningEffort == "low")
        #expect(bareReq.generation.templateKwargs == ["a": JSONValue.string("from_agent"), "b": JSONValue.bool(true)])
        #expect(bareReq.context.speculativeDecoding == true)
        #expect(bareReq.context.keepCacheInRAM == true)
        #expect(bareReq.context.agentReasoningDefaults != nil)

        // Explicit request overrides win while unset fields still inherit from agent.
        let explicitChat = try JSONDecoder().decode(
            ChatCompletionRequest.self,
            from: Data(
                #"{"model":"fixture-local","messages":[{"role":"user","content":"hi"}],"top_p":0.5,"stop":["END_REQ"],"enable_thinking":true,"chat_template_kwargs":{"a":"from_req"}}"#
                    .utf8
            )
        )
        var explicitReq = ResponsesInferenceRequest(chatCompletion: explicitChat)
        HTTPHandler.applyAgentGenerationDefaults(saved, request: explicitChat, to: &explicitReq)
        #expect(explicitReq.generation.topP == 0.5)
        #expect(explicitReq.generation.topK == 42)
        #expect(explicitReq.generation.stop == ["END_REQ"])
        #expect(explicitReq.generation.enableThinking == true)
        #expect(explicitReq.generation.templateKwargs == ["a": JSONValue.string("from_req"), "b": JSONValue.bool(true)])
        #expect(explicitReq.context.keepCacheInRAM == true)
        #expect(explicitReq.context.speculativeDecoding == true)

        // PluginHostContext.enrichRequest threads agent generationSettings identically.
        let ctx = PluginHostContext.AgentContext(
            agentId: UUID(),
            systemPrompt: "sys",
            memorySection: nil,
            model: "fixture-local",
            temperature: 0.3,
            maxTokens: 256,
            generationSettings: saved,
            tools: nil,
            executionMode: .none
        )
        let enriched = PluginHostContext.enrichRequest(
            bareChat,
            context: ctx,
            options: PluginHostContext.InferenceOptions(from: [:])
        )
        #expect(enriched.request.context.keepCacheInRAM == true)
        #expect(enriched.request.context.speculativeDecoding == true)
        #expect(enriched.request.generation.topK == 42)
        #expect(enriched.request.generation.enableThinking == false)
    }

    @Test("missing heads prepare once; Off and returning to Default reuse a compatible graph")
    func graphTransitions() {
        var off = VMLXServerMTPSettings()
        off.mode = .off
        var adaptive = off
        adaptive.mode = .auto
        var inherited = off
        inherited.mode = .familyDefault
        #expect(AgentSpeculationPolicy.requiresPreparation(previous: off, next: adaptive))
        #expect(AgentSpeculationPolicy.requiresPreparation(previous: inherited, next: adaptive))
        #expect(!AgentSpeculationPolicy.requiresPreparation(
            previous: inherited, next: adaptive, hasLoadedStrategy: true))
        #expect(!AgentSpeculationPolicy.requiresPreparation(previous: adaptive, next: off))
        #expect(!AgentSpeculationPolicy.requiresPreparation(previous: adaptive, next: adaptive))
        #expect(!AgentSpeculationPolicy.requiresPreparation(previous: adaptive, next: inherited))
        var changedDrafter = adaptive
        changedDrafter.dflash2DrafterPath = "/fixture/new-drafter"
        #expect(AgentSpeculationPolicy.requiresPreparation(previous: adaptive, next: changedDrafter))
    }

    @Test("Off disables native and external strategy execution even when their weights remain loaded")
    func offDisablesEverySelectedStrategy() throws {
        var off = VMLXServerMTPSettings()
        off.mode = .off
        let strategies: [DraftStrategy] = [
            .nativeMTP(depth: 3), .dspark(drafterPath: URL(fileURLWithPath: "/fixture/d")),
            .uno(adapterPath: URL(fileURLWithPath: "/fixture/u")), .dflash2(drafterPath: URL(fileURLWithPath: "/fixture/d")),
            .dflash(drafterPath: URL(fileURLWithPath: "/fixture/d"), blockSize: 8),
            .ddtree(drafterPath: URL(fileURLWithPath: "/fixture/d"), branchingBudget: 8, blockSize: 8),
        ]
        for external in [false, true] {
            var admission = NativeMTPAdmission()
            admission.externalDrafterSelected = external
            for strategy in strategies {
                #expect(try admission.requestStrategy(loaded: strategy, mtp: off) == nil)
            }
        }
    }

    @Test("capability follows bundle/drafter evidence, not an architecture name list")
    func capabilityMatrix() throws {
        func choices(native: Bool = false, blocked: Bool = false, dflash: Bool = false,
            selected: Bool = false, dspark: Bool = false, dfly2: Bool = false, uno: Bool = false,
            autoDepth: Int? = nil) -> AgentGenerationReasoningChoices
        {
            .init(efforts: nil, supportsThinking: false,
                speculation: .init(name: "fixture", bundleHasMTP: native, isTargetMTPFamily: native,
                    isBlocked: blocked, measuredFamilyAutoDepth: autoDepth, bundledDFlash2: dflash,
                    selectedDFlash2: selected, bundledUno: uno, bundledDSpark: dspark, bundledDFly2: dfly2,
                    statusLine: "fixture"))
        }
        for available in [choices(native: true, autoDepth: 1), choices(dflash: true), choices(selected: true),
            choices(dspark: true), choices(dfly2: true), choices(uno: true), choices(blocked: true, dspark: true),
            choices(blocked: true, dfly2: true)]
        {
            #expect(available.speculation?.speculationAvailable == true)
            try available.validate(settings: .init(speculativeDecoding: true))
        }
        for unavailable in [choices(), choices(native: true, blocked: true)] {
            #expect(throws: (any Error).self) { try unavailable.validate(settings: .init(speculativeDecoding: true)) }
            try unavailable.validate(settings: .init(speculativeDecoding: false))
            try unavailable.validate(settings: .init())
        }
    }

    @Test("cancelling a queued graph upgrade leaves the active generation leased")
    func cancelledWaitDoesNotReleaseAnotherRequest() async throws {
        let name = "agent-preparation-test-\(UUID())"
        await ModelLease.shared.acquire(name)
        let waiting = Task { try await ModelLease.shared.waitForZeroCancellable(name) }
        await Task.yield()
        waiting.cancel()
        do { try await waiting.value; Issue.record("Cancelled wait must throw") } catch is CancellationError {} catch { throw error }
        #expect(await ModelLease.shared.count(for: name) == 1)
        await ModelLease.shared.release(name)
        try await ModelLease.shared.waitForZeroCancellable(name)
        #expect(await ModelLease.shared.count(for: name) == 0)
    }
}

@MainActor
@Suite(.serialized)
struct AgentSpeculationPersistenceTests {
    @Test("reasoning picker replaces only this agent's reasoning and preserves other fields")
    func reasoningPickerScope() async throws {
        try await ChatHistoryTestStorage.run {
            let original = AgentGenerationSettings(topK: 17, enableThinking: false, reasoningEffort: "low",
                templateKwargs: ["thinking": .bool(false), "extraction_schema": .string("kept")],
                speculativeDecoding: true)
            let first = Agent(name: "Reasoning first", generationSettings: original,
                autonomousExec: .init(enabled: false))
            let second = Agent(name: "Reasoning second", generationSettings: original,
                autonomousExec: .init(enabled: false))
            AgentStore.save(first)
            AgentStore.save(second)
            AgentManager.shared.refresh()
            AgentManager.shared.updateReasoning(enableThinking: nil, effort: "medium", for: first.id)
            var saved = try #require(AgentStore.load(id: first.id)?.generationSettings)
            #expect(saved.reasoningEffort == "medium")
            #expect(saved.enableThinking == nil)
            #expect(saved.templateKwargs == ["extraction_schema": .string("kept")])
            #expect(saved.topK == 17 && saved.speculativeDecoding == true)
            #expect(AgentStore.load(id: second.id)?.generationSettings == original)
            AgentManager.shared.updateReasoning(enableThinking: false, effort: nil, for: first.id)
            saved = try #require(AgentStore.load(id: first.id)?.generationSettings)
            #expect(saved.enableThinking == false && saved.reasoningEffort == nil)
            AgentManager.shared.updateReasoning(enableThinking: nil, effort: nil, for: first.id)
            saved = try #require(AgentStore.load(id: first.id)?.generationSettings)
            #expect(!saved.hasReasoningOverride)
            #expect(saved.topK == 17 && saved.speculativeDecoding == true)
            #expect(saved.templateKwargs == ["extraction_schema": .string("kept")])
        }
    }

    @Test("chat picker updates only this agent and reset preserves unrelated overrides")
    func pickerScope() async throws {
        try await ChatHistoryTestStorage.run {
            let first = Agent(name: "Speculation first", generationSettings: .init(topK: 17, speculativeDecoding: false),
                autonomousExec: .init(enabled: false))
            let second = Agent(name: "Speculation second", generationSettings: .init(speculativeDecoding: false),
                autonomousExec: .init(enabled: false))
            AgentStore.save(first)
            AgentStore.save(second)
            AgentManager.shared.refresh()
            AgentManager.shared.updateSpeculativeDecoding(true, for: first.id)
            #expect(AgentStore.load(id: first.id)?.generationSettings?.speculativeDecoding == true)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: first.id)?.speculativeDecoding == true)
            #expect(AgentStore.load(id: second.id)?.generationSettings?.speculativeDecoding == false)
            AgentManager.shared.updateSpeculativeDecoding(nil, for: first.id)
            #expect(AgentStore.load(id: first.id)?.generationSettings == .init(topK: 17))
            AgentManager.shared.updateSpeculativeDecoding(nil, for: second.id)
            #expect(AgentStore.load(id: second.id)?.generationSettings == nil)
            AgentManager.shared.updateSpeculativeDecoding(true, for: Agent.defaultId)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: Agent.defaultId) == nil)
        }
    }

    @Test("keepCacheInRAM persists independently per agent across store reload and preserves other settings")
    func keepCacheInRAMPersistsPerAgentAcrossReload() async throws {
        try await ChatHistoryTestStorage.run {
            let ramAgent = Agent(
                name: "RAM Agent",
                defaultModel: "mlx-community/Qwen3.5-4B-nvfp4",
                generationSettings: .init(topK: 20, keepCacheInRAM: true),
                autonomousExec: .init(enabled: false)
            )
            let ssdAgent = Agent(
                name: "SSD Agent",
                defaultModel: "mlx-community/Qwen3.5-4B-nvfp4",
                generationSettings: .init(topK: 30, keepCacheInRAM: false),
                autonomousExec: .init(enabled: false)
            )
            let inheritAgent = Agent(
                name: "Inherit Agent",
                defaultModel: nil,
                generationSettings: .init(keepCacheInRAM: true),
                autonomousExec: .init(enabled: false)
            )
            AgentStore.save(ramAgent)
            AgentStore.save(ssdAgent)
            AgentStore.save(inheritAgent)
            AgentManager.shared.refresh()

            #expect(AgentStore.load(id: ramAgent.id)?.generationSettings?.keepCacheInRAM == true)
            #expect(AgentStore.load(id: ramAgent.id)?.generationSettings?.topK == 20)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: ramAgent.id)?.keepCacheInRAM == true)

            #expect(AgentStore.load(id: ssdAgent.id)?.generationSettings?.keepCacheInRAM == false)
            #expect(AgentStore.load(id: ssdAgent.id)?.generationSettings?.topK == 30)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: ssdAgent.id)?.keepCacheInRAM == false)

            #expect(AgentStore.load(id: inheritAgent.id)?.defaultModel == nil)
            #expect(AgentManager.shared.effectiveGenerationSettings(for: inheritAgent.id)?.keepCacheInRAM == true)
        }
    }
}
