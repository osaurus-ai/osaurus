// Copyright © 2026 osaurus.

import Foundation
import Testing

@Suite("Runtime source policy")
struct RuntimePolicySourceTests {
    private static func packageRoot() -> URL {
        let here = URL(fileURLWithPath: #filePath)
        var cursor = here.deletingLastPathComponent()  // Service/
        cursor.deleteLastPathComponent()  // Tests/
        return cursor.deletingLastPathComponent()  // OsaurusCore/
    }

    private static func source(_ relativePath: String) throws -> String {
        let url = packageRoot().appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The chat loop's tool_choice comes only from `ChatToolChoicePolicy.resolve`.
    private static func chatToolChoiceComesFromPolicy(_ chatView: String) -> Bool {
        chatView.range(
            of: #"let requestedToolChoice =\s*ChatToolChoicePolicy\.resolve\("#,
            options: .regularExpression) != nil
    }

    private static func functionBody(_ signature: String, in source: String) throws -> String {
        let start = try #require(source.range(of: signature))
        let peers = [
            "\n    private func ",
            "\n    private static func ",
            "\n    private nonisolated static func ",
            "\n    @Test",
        ]
        let end =
            peers.compactMap {
                source.range(of: $0, range: start.upperBound ..< source.endIndex)?.lowerBound
            }
            .min() ?? source.endIndex
        return String(source[start.lowerBound ..< end])
    }

    private static func vmlxPinRevision(in source: String) throws -> String {
        let location = try #require(source.range(of: "https://github.com/osaurus-ai/vmlx-swift"))
        let end = source.index(location.lowerBound, offsetBy: 800, limitedBy: source.endIndex) ?? source.endIndex
        let block = String(source[location.lowerBound ..< end])
        let regex = try NSRegularExpression(pattern: #""?revision"?\s*:\s*"([0-9a-f]{40})""#)
        let range = NSRange(block.startIndex ..< block.endIndex, in: block)
        let match = try #require(regex.firstMatch(in: block, range: range))
        let revisionRange = try #require(Range(match.range(at: 1), in: block))
        return String(block[revisionRange])
    }

    private static func swiftFiles(under relativePath: String) throws -> [URL] {
        let root = packageRoot().appendingPathComponent(relativePath)
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: nil
            )
        else {
            return []
        }

        return enumerator.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "swift" else { return nil }
            return url
        }
    }

    @Test("prefill step: tuning record, then server setting, then the architecture's recommendation")
    func prefillStepFallsBackToArchitectureRecommendation() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        #expect(
            adapter.contains(
                """
                prefillStepSize: ModelPrefillTuningStore.tunedStepSize(for: modelName)
                                ?? runtime.concurrency.prefillStepSize
                                ?? container.recommendedPrefillStepSize,
                """))
    }

    @Test("HTTP max tokens does not invent a hidden reasoning budget; only an explicit request budget arms one")
    func httpMaxTokensDoesNotInventReasoningBudget() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        #expect(!adapter.contains("apiReasoningAnswerBudget"))
        #expect(adapter.contains("Do not invent a reasoning budget from `max_tokens`"))
        let assignments = adapter.components(separatedBy: "mlxParams.requestedReasoningBudgetTokens =").count - 1
        #expect(assignments == 1)
        #expect(adapter.contains("mlxParams.requestedReasoningBudgetTokens = generation.reasoningBudgetTokens"))
    }

    @Test("production prompt entry points wait for the initial plugin catalog")
    func promptCompositionWaitsForPluginCatalog() throws {
        let manager = try Self.source("Managers/Plugin/PluginManager.swift")
        #expect(manager.contains("private var isPromptCatalogReady = false"))
        #expect(manager.contains("func ensurePromptCatalogReady() async"))
        #expect(manager.contains("if let task = activeReloadTask"))
        #expect(manager.contains("isPromptCatalogReady = true"))

        // Lazy loading: the session warm-up file composes no prompt any more
        // (there is no speculative request to compose it for).
        #expect(
            !(try Self.source("Services/Chat/ChatSessionWarmup.swift"))
                .contains("SystemPromptComposer.composeChatContext")
        )
        for path in [
            "Views/Chat/ChatView.swift",
            "Networking/HTTPHandler.swift",
            "Services/Plugin/PluginHostAPI.swift",
        ] {
            let source = try Self.source(path)
            let readiness = try #require(
                source.range(of: "await PluginManager.shared.ensurePromptCatalogReady()")
            )
            let compose = try #require(
                source.range(
                    of: "SystemPromptComposer.composeChatContext",
                    range: readiness.upperBound ..< source.endIndex
                )
            )
            #expect(
                readiness.lowerBound < compose.lowerBound,
                "\(path) must await plugin readiness before composing a cacheable prompt"
            )
        }
    }

    @Test("no speculative prefill or eviction; the only pre-Send load is the typing load")
    func chatWarmupDoesNotSkipSameModelLoadInFlight() throws {
        let warmup = try Self.source("Services/Chat/ChatWarmupController.swift")
        let sessionWarmup = try Self.source("Services/Chat/ChatSessionWarmup.swift")
        let runtime = try Self.source("Services/ModelRuntime.swift")

        for (name, src) in [("ChatWarmupController", warmup), ("ChatSessionWarmup", sessionWarmup)] {
            #expect(!src.contains("streamChat("), "\(name) must not issue a hidden generation")
            #expect(!src.contains("unloadModelsNotIn("), "\(name) must not evict on selection")
            #expect(!src.contains("warmupPrefill"), "\(name) must not build a warm-up request")
        }
        #expect(!sessionWarmup.contains(".preload("), "ChatSessionWarmup must not preload a model")
        // Load Model While Typing: weights only, attributed to the chat so
        // window close and the Idle Limit release it.
        #expect(warmup.components(separatedBy: ".preload(").count == 2)
        #expect(
            warmup.contains("preload(name: model, intent: .background, source: .chatUI)"),
            "a typing load never evicts or cancels another model's load")
        #expect(warmup.contains("snapshot.names.isEmpty"), "a typing load only fills a free slot")
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        #expect(chatView.components(separatedBy: "handleUserStartedTyping(").count == 2)
        let noteDraft = try #require(
            chatView.range(of: "func noteComposerDraft(_ text: String) {").map {
                String(chatView[$0.upperBound...].prefix(400))
            })
        #expect(noteDraft.contains("warmupController.handleUserStartedTyping(session: self)"))
        #expect(!chatView.contains("requireDSV4PreSendWarmupIfNeeded"))
        #expect(!chatView.contains("performModelResidencySwitch"))
        #expect(!chatView.contains("scheduleWarmup(session:"))
        #expect(runtime.contains("Diagnostics only. Do **not** gate a load on this"))
        #expect(runtime.contains("if let existingRecord = loadingTasks[name]"))
        #expect(runtime.contains("refuseBackgroundLoadIfItWouldDisturb"))
    }

    @Test("Makefile builds through workspace resolver mirrors")
    func makefileUsesWorkspaceResolver() throws {
        let source = try Self.source("../../Makefile")

        #expect(source.contains("WORKSPACE := osaurus.xcworkspace"))
        #expect(source.contains("XCODEBUILD_FLAGS ?="))
        #expect(source.contains("xcodebuild -workspace $(WORKSPACE) -scheme $(SCHEME_CLI)"))
        #expect(source.contains("xcodebuild -workspace $(WORKSPACE) -scheme $(SCHEME_APP)"))
        #expect(source.contains("$(XCODEBUILD_FLAGS)"))
        #expect(
            !source.contains("xcodebuild -project $(PROJECT)"),
            "project-only builds bypass workspace SwiftPM mirrors and can resolve incompatible upstream pins"
        )
    }

    @Test("AppDelegate leaves DSV4 cache topology to vmlx")
    func appDelegateDoesNotForceDSV4DiagnosticCacheMode() throws {
        let source = try Self.source("AppDelegate.swift")

        #expect(
            !source.contains("setenv(\"DSV4_KV_MODE\""),
            "osaurus must not force DSV4_KV_MODE; unset keeps vmlx's SWA+CSA+HSA default"
        )
        #expect(
            !source.contains("DSV4_KV_MODE=full"),
            "full KV mode is diagnostic-only and drops DSV4 hybrid pool cache"
        )
        #expect(source.contains("SWA+CSA+HSA"))
    }

    @Test("AppDelegate starts storage-heavy embedding init off the main actor")
    func appDelegateDoesNotBlockServerStartupOnEmbeddingStorageInit() throws {
        let source = try Self.source("AppDelegate.swift")
        let toolIndex = try Self.source("Services/Tool/ToolIndexService.swift")

        #expect(source.contains("let embeddingInitTask = Task.detached(priority: .utility)"))
        #expect(source.contains("await serverController.startServer()"))
        #expect(source.contains("syncFromRegistry(rebuildVectorIndex: false)"))
        #expect(!source.contains("rebuildSearchIndexesInBackground()"))
        #expect(
            source.range(of: "let embeddingInitTask = Task {") == nil,
            "startup memory/vector initialization must not inherit MainActor and block server startup"
        )
        #expect(
            source.range(
                of:
                    "await ToolIndexService.shared.syncFromRegistry()\n            await SkillSearchService.shared.rebuildIndex()"
            ) == nil,
            "startup must not await the full VecturaKit tool/skill/method rebuild before health/API can respond"
        )
        let registerStart = try #require(toolIndex.range(of: "public func onToolRegistered("))
        let registerEnd = try #require(
            toolIndex.range(
                of: "/// Remove a tool from the index when unregistered",
                range: registerStart.upperBound ..< toolIndex.endIndex
            )
        )
        let registerBody = String(toolIndex[registerStart.lowerBound ..< registerEnd.lowerBound])
        #expect(registerBody.contains("ToolDatabase.shared.upsertEntry(entry)"))
        #expect(
            registerBody.contains("ToolSearchService.shared.indexEntry"),
            "live dynamic-tool registration must incrementally update the vector catalog"
        )
        #expect(
            !registerBody.contains("ToolSearchService.shared.initialize")
                && !registerBody.contains("ToolSearchService.shared.rebuildIndex"),
            "live registration may queue/index one entry but must not initialize or rebuild the embedding index"
        )
    }

    @Test("Memory vector search skips vMLX embeddings while local model is resident")
    func memoryVectorSearchSkipsResidentMLXModel() throws {
        let source = try Self.source("Services/Memory/MemorySearchService.swift")

        #expect(source.contains("OSAURUS_DISABLE_MEMORY_VECTOR_SEARCH"))
        #expect(source.contains("ModelRuntime.shared.cachedModelSummaries()"))
        #expect(source.contains("residentModels.isEmpty"))
        #expect(source.contains("using SQL text fallback"))

        for operation in [
            "indexPinnedFact",
            "indexEpisode",
            "indexTranscriptTurn",
            "searchPinnedFacts",
            "searchEpisodes",
            "searchTranscript",
            "rebuildIndex",
        ] {
            #expect(
                source.contains("vectorWorkAllowed(\"\(operation)\")"),
                "MemorySearchService must guard \(operation) before VecturaKit/vMLX embedding work"
            )
        }
    }

    @Test("AppDelegate binds HTTP server before Parakeet/CoreML startup")
    func appDelegateStartsServerBeforeSpeechAutoload() throws {
        let source = try Self.source("AppDelegate.swift")
        let serverTask = try #require(source.range(of: "let serverStartupTask = Task { @MainActor in"))
        let serverStart = try #require(source.range(of: "await serverController.startServer()"))
        let storagePrewarm = try #require(source.range(of: "prewarmCurrentKeyOffCooperativeExecutor()"))
        let modelCachePrewarm = try #require(source.range(of: "await ModelPickerItemCache.shared.prewarmModelCache()"))
        let schedulerStart = try #require(source.range(of: "EventManager.shared.start()"))
        let speechAutoload = try #require(source.range(of: "await SpeechService.shared.autoLoadIfNeeded()"))

        #expect(serverTask.lowerBound < modelCachePrewarm.lowerBound)
        #expect(serverStart.lowerBound < schedulerStart.lowerBound)
        #expect(serverStart.lowerBound < speechAutoload.lowerBound)
        #expect(serverStart.lowerBound < storagePrewarm.lowerBound)
        #expect(source.contains("await serverStartupTask.value"))
        #expect(source.contains("MCPProviderManager.shared.connectEnabledProviders()"))
        #expect(source.contains("RemoteProviderManager.shared.connectEnabledProviders()"))
    }

    @Test("AppDelegate does not read the storage key before database opens")
    func appDelegateDoesNotReadStorageKeyBeforeDatabaseOpen() throws {
        let source = try Self.source("AppDelegate.swift")
        let firstDatabaseOpen = try #require(source.range(of: "try MemoryDatabase.shared.open()"))
        let storageGate = try #require(source.range(of: "StorageKeyManager.shared.hasCachedKey"))

        #expect(storageGate.lowerBound < firstDatabaseOpen.lowerBound)
        #expect(!source.contains("try? StorageKeyManager.shared.prewarmCurrentKey()"))
        #expect(source.contains("Task.detached(priority: .utility)"))
        #expect(source.contains("prewarmCurrentKeyOffCooperativeExecutor()"))
    }

    @Test("chat session list does not unlock storage key on init")
    func chatSessionListDoesNotUnlockStorageKeyOnInit() throws {
        let manager = try Self.source("Managers/Chat/ChatSessionsManager.swift")
        let initStart = try #require(manager.range(of: "private init() {"))
        let initEnd = try #require(
            manager.range(of: "    }\n\n    // MARK: - Public API", range: initStart.upperBound ..< manager.endIndex)
        )
        let initBody = String(manager[initStart.lowerBound ..< initEnd.upperBound])
        #expect(!initBody.contains("prewarmCurrentKeyOffCooperativeExecutor()"))

        // Chats live in the sync store, which holds its own keys. Its
        // Keychain reads must stay off the main thread (Sentry
        // APPLE-MACOS-40/41/42 showed Keychain reads hanging there).
        let store = try Self.source("Models/Chat/ChatSessionStore.swift")
        #expect(!store.contains("StorageKeyManager"))
        #expect(!store.contains("prewarmCurrentKey()"))
        let ensureOpen = try #require(store.range(of: "private static func ensureOpen() {"))
        let rest = ensureOpen.upperBound ..< store.endIndex
        let mainThread = try #require(
            store.range(of: "if Thread.isMainThread, !RuntimeEnvironment.isUnderTests {", range: rest)
        )
        let background = try #require(
            store.range(of: "SyncService.shared.openInBackground()", range: mainThread.upperBound ..< store.endIndex)
        )
        let synchronous = try #require(store.range(of: "try store.open()", range: rest))
        #expect(background.lowerBound < synchronous.lowerBound)
    }

    @Test("memory ingest fails fast when memory is disabled")
    func memoryIngestFailsFastWhenMemoryDisabled() throws {
        let source = try Self.source("Networking/HTTPHandler.swift")
        let disabledGate = try #require(source.range(of: "guard MemoryConfigurationStore.load().enabled else"))
        let waitForOpen = try #require(source.range(of: "MemoryDatabase.waitForSharedOpen(timeoutSeconds: 8)"))

        #expect(disabledGate.lowerBound < waitForOpen.lowerBound)
        #expect(source.contains(#""error":"memory_disabled""#))
        #expect(source.contains(#"errorMessage: "memory disabled""#))
    }

    @Test("self-scheduled wake-ups start with the event manager, not a second scheduler")
    func selfScheduleRidesOnTheEventManager() throws {
        let source = try Self.source("AppDelegate.swift")
        #expect(source.contains("EventManager.shared.start()"))
        #expect(!source.contains("NextRunScheduler"))
        #expect(!source.contains("storageKeyPrewarmTask"))
    }

    @Test("storage key fails closed instead of minting a replacement over existing encrypted data")
    func storageKeyFailsClosedWhenEncryptedDataExists() throws {
        let source = try Self.source("Identity/StorageKeyManager.swift")

        // The fail-closed guard and its error must exist.
        #expect(source.contains("case keyUnavailableForExistingData"))
        #expect(source.contains("encryptedArtifactsExist()"))

        // The guard must sit *between* a missed key read and the
        // generate-and-persist fallback so a populated install can never re-key
        // itself and orphan the user's encrypted data.
        let readBranch = try #require(source.range(of: "let existing = try readKeychainKey()"))
        let failClosed = try #require(
            source.range(of: "throw StorageKeyError.keyUnavailableForExistingData")
        )
        let generate = try #require(source.range(of: "key = try generateAndPersistKey()"))
        #expect(readBranch.lowerBound < failClosed.lowerBound)
        #expect(failClosed.lowerBound < generate.lowerBound)

        // Existence is judged from files that are actually encrypted across
        // the whole catalog, not from file size (a plaintext store isn't
        // evidence of a key; see StorageEncryptionToggleTests).
        #expect(source.contains("StorageDatabaseCatalog.databaseTargets()"))
        #expect(source.contains("StorageFileFormat.detect(path: path) == .encrypted"))
        #expect(!source.contains("attributesOfItem"))
    }

    @Test("startup avoids storage-key reads and background Keychain queries skip authentication UI")
    func startupAvoidsStorageKeyReadsAndBackgroundKeychainsSkipAuthenticationUI() throws {
        let storageKey = try Self.source("Identity/StorageKeyManager.swift")
        #expect(storageKey.contains("kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip"))
        #expect(storageKey.contains("cachedReadFailureStatus"))
        #expect(storageKey.contains("errSecInteractionNotAllowed"))
        #expect(storageKey.contains("public var hasCachedKey: Bool"))

        let appDelegate = try Self.source("AppDelegate.swift")
        // The storage key cache is warmed by an explicit prewarm that
        // must stay off the launch-critical main-actor path so a slow
        // Keychain read cannot prevent the local HTTP server from
        // binding.
        #expect(!appDelegate.contains("try? StorageKeyManager.shared.prewarmCurrentKey()"))
        #expect(appDelegate.contains("prewarmCurrentKeyOffCooperativeExecutor()"))
        #expect(appDelegate.contains("Task.detached(priority: .utility)"))
        #expect(appDelegate.contains("Storage-dependent search/index services disabled"))
        #expect(appDelegate.contains("guard StorageKeyManager.shared.hasCachedKey else"))

        let chatSessions = try Self.source("Managers/Chat/ChatSessionsManager.swift")
        #expect(!chatSessions.contains("prewarmCurrentKeyOffCooperativeExecutor()"))

        let apiKeys = try Self.source("Identity/APIKeyManager.swift")
        // The metadata blob now loads through the shared non-interactive store.
        #expect(apiKeys.contains("Keychain.read("))
        #expect(apiKeys.contains("private init() {}"))
        #expect(apiKeys.contains("private func ensureLoadedFromKeychain()"))
        #expect(!apiKeys.contains("private init() {\n        keys = Self.loadFromKeychain()"))

        let masterKey = try Self.source("Identity/MasterKey.swift")
        #expect(masterKey.contains("if context.interactionNotAllowed"))
        #expect(masterKey.contains("query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip"))

        let server = try Self.source("Networking/OsaurusServer.swift")
        #expect(server.contains("context.interactionNotAllowed = true"))
        #expect(server.contains("LazyAPIKeyValidatorSnapshot"))
        #expect(server.contains("apiKeyValidatorProvider: { validatorSnapshot.value() }"))
        #expect(!server.contains("let validator = Self.buildValidator"))

        let managementBadges = try Self.source("Managers/ManagementBadgeStore.swift")
        #expect(!managementBadges.contains("MasterKey.exists()"))
        #expect(managementBadges.contains("startup badges must not trigger"))

        let serverView = try Self.source("Views/Settings/ServerView.swift")
        #expect(!serverView.contains("if OsaurusIdentity.exists()"))
        #expect(!serverView.contains(".onAppear {\n            reloadAccessKeys()"))
        #expect(serverView.contains("reloadAccessKeys(readKeychain: true)"))
    }

    @Test("automatic relay identity assignment keeps Keychain work off the main actor")
    func automaticRelayIdentityAssignmentKeepsKeychainWorkOffMainActor() throws {
        let agentManager = try Self.source("Managers/AgentManager.swift")
        let remoteAccess = try Self.source("Views/Sharing/RemoteAccessSection.swift")
        let relayManager = try Self.source("Networking/RelayTunnelManager.swift")

        #expect(agentManager.contains("func assignAddressInBackground(to agent: Agent)"))
        #expect(agentManager.contains("Task.detached(priority: .userInitiated)"))
        #expect(remoteAccess.contains("agentManager.assignAddressInBackground(to: agent)"))
        #expect(!remoteAccess.contains("try? agentManager.assignAddress(to: agent)"))
        #expect(relayManager.contains("AgentManager.shared.assignAddressInBackground(to: agent)"))
        #expect(!relayManager.contains("try? AgentManager.shared.assignAddress(to: agent)"))
    }

    @Test("plugin host inference carries agent memory like HTTP chat")
    func pluginHostInferenceInjectsAgentMemoryPrefix() throws {
        let source = try Self.source("Services/Plugin/PluginHostAPI.swift")

        #expect(source.contains("let memorySection: String?"))
        #expect(source.contains("query: extractLatestUserQuery(from: messages)"))
        #expect(source.contains("messages: messages"))
        #expect(source.contains("memorySection: composed.memorySection"))
        // Memory rides the latest user message via the session-stable frozen
        // prefix path (KV-safe across requests), not a per-request injection
        // that vanishes from the next request's history.
        #expect(source.contains("SystemPromptComposer.applyFrozenMemoryPrefixes("))
        #expect(source.contains("memorySection: ctx.memorySection"))
        #expect(source.contains("frozen: frozenUserPrefixes"))
        #expect(source.contains("recordUserPrefix("))
        #expect(!source.contains("SystemPromptComposer.injectMemoryPrefix("))
    }

    @Test("plugin host inference defaults to a real tool loop")
    func pluginHostInferenceDefaultsToMultiIterationTools() throws {
        let source = try Self.source("Services/Plugin/PluginHostAPI.swift")

        #expect(
            source.contains("private static let defaultMaxIterations = 30"),
            "Plugin complete/complete_stream callers that omit max_iterations must get the same real multi-step budget as HTTP chat; Qwen-style tool/result loops can exceed a tiny default."
        )
        #expect(
            source.contains("private static let maxIterationsCap = 120"),
            "Plugin callers that explicitly request a deeper tool loop need headroom above the default without making the loop unbounded."
        )
        #expect(!source.contains("private static let defaultMaxIterations = 1"))
        #expect(!source.contains("private static let defaultMaxIterations = 8"))

        let chatConfig = try Self.source("Models/Chat/ChatConfiguration.swift")
        #expect(chatConfig.contains("maxToolAttempts: 30"))

        let http = try Self.source("Networking/HTTPHandler.swift")
        #expect(http.contains("await MainActor.run"))
        #expect(http.contains("ChatConfigurationStore.load().maxToolAttempts ?? 30"))
        #expect(http.contains("let maxIterations = max(1, min(configuredMaxToolAttempts, 120))"))
    }

    @Test("raw inference surfaces never write chat history")
    func rawInferenceSurfacesNeverWriteChatHistory() throws {
        let http = try Self.source("Networking/HTTPHandler.swift")
        let start = try #require(http.range(of: "private func handleChatCompletions("))
        let end = try #require(http.range(of: "private func handleChatNDJSON(", range: start.upperBound ..< http.endIndex))
        let chatCompletions = http[start.lowerBound ..< end.lowerBound]
        #expect(!chatCompletions.contains("ChatHistoryWriter"))
        #expect(!chatCompletions.contains("X-Persist"))

        let plugin = try Self.source("Services/Plugin/PluginHostAPI.swift")
        #expect(!plugin.contains("ChatHistoryWriter"))
        #expect(!plugin.contains("persistInference"))
        #expect(!plugin.contains("persistStreamingInference"))
    }

    @Test("chat session manager loads synchronously on init so first read sees populated sessions")
    func chatSessionManagerRefreshDoesNotSynchronouslyOpenHistoryOnInit() throws {
        let source = try Self.source("Managers/Chat/ChatSessionsManager.swift")
        let initStart = try #require(source.range(of: "private init() {"))
        let initEnd = try #require(
            source.range(of: "    }\n\n    // MARK: - Public API", range: initStart.upperBound ..< source.endIndex)
        )
        let initBody = source[initStart.lowerBound ..< initEnd.upperBound]

        // Synchronous load is the contract: `ChatWindowState.init` reads
        // `manager.sessions(for:)` immediately, and the Combine
        // subscription downstream drops its first emission, so any
        // deferred refresh strands the sidebar empty until the user
        // manually triggers a refresh.
        #expect(initBody.contains("sessions = ChatSessionStore.loadAll()"))
        #expect(!initBody.contains("Task { @MainActor [weak self] in"))
        #expect(!initBody.contains("prewarmCurrentKeyOffCooperativeExecutor()"))
    }

    @Test("remote provider autoconnect keeps Keychain reads off MainActor")
    func remoteProviderAutoconnectKeepsKeychainReadsOffMainActor() throws {
        let manager = try Self.source("Managers/RemoteProviderManager.swift")
        let connectStart = try #require(manager.range(of: "public func connect(providerId: UUID) async throws"))
        let disconnectStart = try #require(manager.range(of: "public func disconnect(providerId: UUID)"))
        let connectBody = String(manager[connectStart.lowerBound ..< disconnectStart.lowerBound])

        #expect(!connectBody.contains("provider.getOAuthTokens()"))
        #expect(!connectBody.contains("provider.resolvedHeaders()"))
        #expect(connectBody.contains("await provider.getOAuthTokensOffMainActor()"))
        #expect(connectBody.contains("await provider.resolvedHeadersOffMainActor()"))

        let service = try Self.source("Services/Provider/RemoteProviderService.swift")
        let fetchStart = try #require(
            service.range(of: "public static func fetchModels(from provider: RemoteProvider) async throws")
        )
        let decodeStart = try #require(service.range(of: "static func decodeOpenAICompatibleModelsResponse"))
        let fetchBody = String(service[fetchStart.lowerBound ..< decodeStart.lowerBound])

        #expect(!fetchBody.contains("provider.getOAuthTokens()"))
        #expect(!fetchBody.contains("provider.resolvedHeaders()"))
        #expect(fetchBody.contains("await provider.getOAuthTokensOffMainActor()"))
        #expect(fetchBody.contains("await provider.resolvedHeadersOffMainActor()"))
    }

    @Test("remote model snapshot timeout does not await a cancelled MainActor child")
    func remoteModelSnapshotTimeoutIsUnstructured() throws {
        let source = try Self.source("Networking/HTTPHandler.swift")
        let snapshot = try #require(source.range(of: "remoteOpenAIModelsSnapshot"))
        let show = try #require(source.range(of: "private func handleShowEndpoint"))
        let body = String(source[snapshot.lowerBound ..< show.lowerBound])

        #expect(
            !body.contains("withTaskGroup"),
            "`withTaskGroup` waits for cancelled children at scope exit, so it cannot timeout a MainActor task stuck in Keychain"
        )
        #expect(body.contains("CheckedContinuation"))
    }

    @Test("sandbox prompt lists secret IDs without decrypting secret values")
    func sandboxPromptListsSecretIDsWithoutDecryptingValues() throws {
        let keychain = try Self.source("Services/Keychain/AgentSecretsKeychain.swift")
        #expect(keychain.contains("public static func secretIDs(agentId: UUID) -> [String]"))

        let composer = try Self.source("Services/Chat/SystemPromptComposer.swift")
        let sandboxStart = try #require(
            composer.range(of: "if !effectiveToolsOff, executionMode.usesSandboxTools")
        )
        let sandboxEnd = try #require(
            composer.range(
                of: "} else if !effectiveToolsOff, let folder = executionMode.folderContext",
                range: sandboxStart.upperBound ..< composer.endIndex
            )
        )
        let sandboxBody = String(composer[sandboxStart.lowerBound ..< sandboxEnd.lowerBound])

        #expect(sandboxBody.contains("CredentialResolver.availableKeys(agentId: agentId)"))
        #expect(!sandboxBody.contains("AgentSecretsKeychain.getAllSecrets"))

        let resolver = try Self.source("Services/Credentials/CredentialResolver.swift")
        let namesStart = try #require(resolver.range(of: "public static func availableKeys(agentId: UUID"))
        let namesEnd = try #require(
            resolver.range(of: "public static func sandboxPluginEnvironment(", range: namesStart.upperBound ..< resolver.endIndex)
        )
        let namesBody = String(resolver[namesStart.lowerBound ..< namesEnd.lowerBound])
        #expect(namesBody.contains("AgentSecretsKeychain.secretIDs(agentId: agentId)"))
        #expect(!namesBody.contains("legacyFilteredSecrets"))
        #expect(!namesBody.contains(".value("))
    }

    @Test("background Keychain reads use noninteractive authentication contexts")
    func keychainReadsUseNonInteractiveAuthenticationContexts() throws {
        let helper = try Self.source("Services/Keychain/KeychainQueryHelpers.swift")
        #expect(helper.contains("context.interactionNotAllowed = true"))
        #expect(helper.contains("disablesKeychainForProcess"))

        for path in [
            "Services/Provider/RemoteProviderKeychain.swift",
            "Services/Keychain/AgentSecretsKeychain.swift",
            "Services/Keychain/ToolSecretsKeychain.swift",
            "Services/MCP/MCPProviderKeychain.swift",
        ] {
            let source = try Self.source(path)
            #expect(
                source.contains("if KeychainQueryHelpers.disablesKeychainForProcess")
                    || source.contains("if KeychainQueryHelpers.disablesKeychain(for: service)"),
                "\(path) must skip the Keychain when it is disabled")
            let queryCount =
                source.components(separatedBy: "kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip").count
                - 1
            let contextCount =
                source.components(
                    separatedBy: "kSecUseAuthenticationContext as String: KeychainQueryHelpers.nonInteractiveContext()"
                ).count - 1
            #expect(contextCount >= queryCount)
        }

        // The shared store performs the actual reads for those wrappers, so it
        // must pair every UI-skip with a non-interactive authentication context.
        let store = try Self.source("Services/Keychain/Keychain.swift")
        let storeQueryCount =
            store.components(separatedBy: "kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip").count - 1
        let storeContextCount =
            store.components(
                separatedBy: "kSecUseAuthenticationContext as String: KeychainQueryHelpers.nonInteractiveContext()"
            ).count - 1
        #expect(storeQueryCount >= 1)
        #expect(storeContextCount >= storeQueryCount)

        let storageKey = try Self.source("Identity/StorageKeyManager.swift")
        #expect(storageKey.contains("kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip"))
        #expect(!storageKey.contains("KeychainQueryHelpers.nonInteractiveContext()"))
        #expect(storageKey.contains("if Self.disablesKeychainForProcess { return nil }"))
        #expect(storageKey.contains("if Self.disablesKeychainForProcess { return }"))
    }

    @Test("secret stores route through the shared legacy Keychain helper")
    func keychainWrappersUseSharedHelper() throws {
        // The credential + blob wrappers route every secret through the shared
        // Keychain helper rather than open-coding SecItem queries.
        for path in [
            "Services/Provider/RemoteProviderKeychain.swift",
            "Services/MCP/MCPProviderKeychain.swift",
            "Services/Keychain/ToolSecretsKeychain.swift",
            "Services/Keychain/AgentSecretsKeychain.swift",
            "Identity/APIKeyManager.swift",
            "Identity/WhitelistStore.swift",
            "Identity/RevocationStore.swift",
        ] {
            let source = try Self.source(path)
            #expect(
                source.contains("Keychain."),
                "\(path) must route secrets through the shared Keychain helper"
            )
        }

        // The restricted keychain-access-groups entitlement must stay out of the
        // Developer ID build: it requires a provisioning profile we don't ship,
        // so its presence makes AMFI kill the app at launch.
        let entitlements = try Self.source("../../App/osaurus/osaurus.entitlements")
        #expect(!entitlements.contains("keychain-access-groups"))
    }

    @Test("ServerController relies on NIO bind instead of a startup port probe")
    func serverControllerDoesNotPreflightPortWithNetworkConnection() throws {
        let source = try Self.source("Networking/ServerController.swift")

        #expect(!source.contains("import Network"))
        #expect(!source.contains("NWConnection"))
        #expect(!source.contains("isAnyListenerActive"))
        #expect(source.contains("try await server.start("))
        #expect(
            source.contains("\"Port \\(configuration.port) is already in use. Choose a different port in Settings.\"")
        )
    }

    @Test("HTTP server does not close long local inference for NIO idle timeout")
    func osaurusServerDoesNotInstallNIOIdleTimeoutForInferenceChannels() throws {
        let source = try Self.source("Networking/OsaurusServer.swift")
        let initializerStart = try #require(source.range(of: ".childChannelInitializer { channel in"))
        let initializerEnd = try #require(
            source.range(of: ".childChannelOption", range: initializerStart.upperBound ..< source.endIndex)
        )
        let initializer = String(source[initializerStart.lowerBound ..< initializerEnd.lowerBound])

        #expect(initializer.contains("ConnectionLimitHandler()"))
        #expect(initializer.contains("HTTPHandler("))
        #expect(!initializer.contains("IdleStateHandler("))
        #expect(!initializer.contains("writeTimeout:"))
        #expect(!initializer.contains("allTimeout:"))
        #expect(
            initializer.contains("long local non-streaming"),
            "source comment should preserve why NIO idle timeouts break slow local /v1/chat/completions"
        )
    }

    @Test("vmlx pin uses consolidated package with runtime hardening")
    func vmlxPinIncludesRuntimeHardening() throws {
        let manifest = try Self.source("Package.swift")
        let coreResolved = try Self.source("Package.resolved")
        let workspaceResolved = try Self.source(
            "../../osaurus.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        )
        let appResolved = try Self.source(
            "../../App/osaurus.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        )

        // The synchronized revision keeps the consolidated vmlx-swift pin for Osaurus
        // with vendored Jinja/Hub/Tokenizers/Transformers exposed through
        // VMLX-prefixed products, plus the Qwen3.6 MXFP affine metadata,
        // MoE router-gate load hardening, native-MTP speedup proof gate,
        // parser override load bridge, complete SSM companion-cache guard,
        // Qwen3.6 native-MTP alias recognition, and expanded loaded
        // cache-topology snapshotting for server-side cache autodetect, and
        // quantization-bound native-MTP tuning for MXFP8 launch safety, and
        // ZAYA1-VL reasoning-parser fallback separation, tuned native-MTP
        // server autodetect by default, and MXFP8 artifact-evidence tuning
        // acceptance, plus DSV4 DSML tool protocol hardening for no-arg
        // invokes, schema-valid and schema-less inline JSON fallback,
        // malformed JSON-shaped tool-attempt quarantine, and truncated
        // schema-less JSON tool-attempt quarantine at EOS, plus live
        // bare-name key/value DSV4 tool attempts such as
        // `file_read\npath=...` being parsed as tools instead of visible text,
        // and Qwen multi-turn tool/cache matrix coverage staying present in
        // the vMLX regression harness, plus the Nemotron Omni tool-template
        // fallback that keeps tool schemas rendered through the model-native
        // [AVAILABLE_TOOLS]/XML function-call contract instead of leaking
        // role-token/DSML fragments in Osaurus tool turns, plus the Gemma4
        // Zyphra XML tool-call parser used by live JANG_4M multiline tool
        // envelopes, plus Gemma4 unified 12B config dispatch, processor
        // tool-schema preservation, quoted native call:value parsing, the
        // explicit unsupported boundary for unproven unified image/audio/video,
        // and Gemma4 proportional RoPE support needed by full-attention layers,
        // plus safe auto-enabled Nemotron Ultra JANGTQ streaming dispatch that
        // avoids full expert materialization for 512-expert stacked-only models,
        // with Nemotron Ultra BF16 activation retention, weighted MoE
        // fast-path controls wired behind explicit disable env vars, and the
        // native Nemotron XML tool fallback preserving required parameter
        // metadata for strict tool choice, plus the Nemotron Ultra resident
        // perf harness load split and mmap growing-cache proof for
        // disk-backed hybrid SSM companion hits, plus the Nemotron Ultra
        // mamba_projection role alias so Osaurus auto-settings consume the
        // same 8-bit affine Mamba projection metadata as mamba_proj-stamped
        // bundles, plus the Nemotron-H JANGTQ mmap auto-BF16 load path that
        // keeps TQ tensors raw while promoting non-TQ tensors out of fp16
        // AsType-heavy decode, plus streamed DSV4 request-tool prefix
        // buffering, the Gemma4 native tool-call parser regression pin,
        // generation-config suppress_tokens propagation, seed-boundary
        // hybrid SSM full-hit restore, Nemotron-H Mamba cache-offset and
        // SSM dtype parity, the stacked Nemotron JANGTQ scored
        // down-projection kernel kept opt-in after live Ultra rows showed it
        // regresses the default decode path, and the Gemma native tool-call
        // parser/cache hardening plus LFM/ZAYA cache proof pins carried by
        // the current vMLX runtime branch, including stale ZAYA tool-template
        // shim detection so tagged but non-choice-aware local templates do not
        // bypass required-tool handling, the LFM required-tool solo
        // disk-restore skip plus schema-validated Pythonic parser hardening,
        // and the cross-target MLX test lock that prevents the Gemma4
        // audio/media/cache source proof from crashing under Swift Testing,
        // and the Gemma4 required-tool template ordering fix that keeps
        // preserving-newlines user content as the final model-visible copy
        // target before generation, plus the memory-safety resolver fix that
        // preserves explicit disabled prefix-cache settings and disables
        // dependent paged-KV/block-disk cache topology instead of forcing the
        // default cache stack back on,
        // plus the DiffusionGemma MoE-router crash fix that dequantizes the
        // QuantizedEmbedding tied head before the soft self-conditioning
        // matmul so the 26B-A4B diffusion router no longer traps (SIGTRAP)
        // on denoising step >= 2,
        // plus the slider-aware KV/context cap with TurboQuant-inform
        // over-budget warning, the Gemma tool-path prose de-scramble
        // (ToolCallProcessor bare-call buffer + whitespace-leading fix), the
        // SWA/rotating warm prefix-cache reuse that skips re-prefill on a full
        // hit (narrowed to standalone rotating windows only), and the
        // matching prefix-hit diagnostics that count disk-tier reuse.
        // That avoids Xcode PIF
        // duplicate-product collisions with the app graph while keeping yyjson
        // as one shared C dependency. Osaurus must not carry SwiftPM
        // moduleAliases for that collision.
        // plus the quadratic-BPE merge fix (O(n^2) -> O(n log n) on long
        // whitespace-free pre-tokens) that collapses multi-second prefill on
        // tool-heavy prompts while staying byte-identical to canonical output
        // even on non-monotonic whitespace merge ranks,
        // plus the Gemma nested-object tool-call argument parse fix
        // (vmlx-swift#76): GemmaFunctionParser now recurses into `{...}` values
        // so object-typed tool parameters arrive as objects, not raw strings.
        // plus vmlx-swift#82: BatchEngine drains the GPU (Stream().synchronize)
        // before finishing the stream so the chat→image handoff cannot race the
        // async eval tail (fixes the concurrent-GPU SIGSEGV/commit-assert), and
        // JangLoader loads a standalone chat_template.jinja when
        // tokenizer_config.json carries no inline template (fixes empty output
        // on LFM2.5 + VibeThinker bundles),
        // plus vmlx-swift#84: Mistral3/Pixtral VLM bundles in the standard
        // Hugging Face layout (flat top-level rope_theta, and image-processor
        // params split across preprocessor_config.json + processor_config.json)
        // now load instead of fatally crashing at model-load — the language
        // attention falls back to flat rope_theta and the processor config
        // accepts both nested and flat image-processor layouts (fixes the
        // Sentry EXC_BREAKPOINT on Mistral-Small / Ministral / Pixtral).
        // plus vmlx-swift#104: ImageIO.writePNG dropped its needless @MainActor
        // isolation, so the MLX eval() it triggers no longer blocks the main
        // thread during image generation (fixes the Sentry App Hanging report
        // in ZImage.performGenerate).
        // plus the deterministic-load checkpoint: the shared RMSNorm
        // convention resolver (vmlx-swift#102) and the full
        // order-dependent-load sweep (vmlx-swift#108) that remove every
        // per-process-random Dictionary/Set-order load decision (no more
        // ~7.5% "degenerates until reload" loads), the Mistral3 VLM fix
        // (vmlx-swift#107) that honors the bundle's longest_edge instead of
        // crushing images to 336px, and the stop-string fix (vmlx-swift#109)
        // that discards post-stop buffers at end-of-stream so text after a
        // matched stop string can no longer leak into responses,
        // plus the orphan tool-call closer strip (vmlx-swift#115) that
        // removes stray `</parameter></function></zyphra_tool_call>`
        // closer runs from the visible stream in ZAYA / Gemma-4
        // agent-loop rows,
        // plus the GPU-stream-driver serialization (vmlx-swift#116) that
        // re-locks eval/asyncEval/item + synchronize/clearCache to kill the
        // Metal concurrent-encoder crash class (Sentry: end_encoding,
        // "encoder already encoding", addCompletedHandler-after-commit,
        // set_input_array double-free), and the NormConventionResolver
        // fallback (vmlx-swift#117) so an unrecognized norm_convention
        // declaration defers to the order-independent vote instead of
        // silently disabling the (1+weight) RMSNorm shift, plus the
        // incremental tool-call envelope progress event
        // (vmlx-swift#119, `Generation.toolCallProgress`) that lets the
        // native chat show a live "Preparing tool call" card during a long
        // buffered tool write instead of a frozen typing indicator.
        // Now also carries vmlx-swift#123 (production crash-trap fixes):
        // Qwen3VL low-rank position-id normalization + per-sequence rope
        // delta broadcast, Gemma4/NemotronH guards against the rank-0/empty
        // results a failed MLX op returns inside a withError scope, and
        // non-trapping compiled-closure failure paths — so recorded MLX
        // errors surface instead of dying in Swift bounds checks.
        // Now also carries the default-on hybrid-SSM prefix-cache reuse
        // (vmlx-swift#125, gen-suffix-stripped store + post-answer SSM
        // re-derive, proven cache-ON == cache-OFF byte-identical on
        // qwen3_5_moe GatedDeltaNet MoE + nemotron Mamba-2, inert on dense),
        // the completed split-subscript crash-guard sweep across every
        // SSM/hybrid mixer (vmlx-swift#126), and the ZAYA tool-aware template
        // activation from source_model.architecture (vmlx-swift#127) that
        // stops JANGTQ ZAYA bundles leaking raw tool-call XML.
        //
        // Now also carries the cache-store memory budget on all four KV store
        // paths and the Hunyuan bare-marker aliases (vmlx-swift#139), the
        // host-scaled store margin plus the Hy3 reasoning-stamp demotion pin
        // (#140), and the memory-safety level actually reaching the prefix-cache
        // store (#141) -- the "Safety Level" slider used to be a stored field no
        // resolver read, so it moved nothing.
        //
        // Now also carries native schema-2 affine1 JANG loading and Metal
        // execution, Qwen3-VL tool-schema preservation, bounded media-cache
        // cleanup (vmlx-swift#149), and the Nemotron Omni projector,
        // bounded-media-prefill, and safe hybrid media-prefix fixes (#156),
        // plus the paged-cache chain pinning, leaf-first release order, and
        // bounded hybrid companion-state replay proven in vmlx-swift#161,
        // followed by recurrent prompt-snapshot detachment and caller-cache
        // reset after an unverified coordinator miss in vmlx-swift#163.
        //
        // vmlx-swift#175 preserves integer-valued JSON tool arguments as
        // integers across the Foundation bridge (instead of silently turning
        // `1` into `true`) and keeps nested Qwen XML argument marks lossless.
        // vmlx-swift#177 adds the awaited direct-generation cancellation/drain
        // boundary required before Osaurus can admit the next solo request.
        // vmlx-swift#179 adds schema-bound recovery for Qwen XML
        // array<string> arguments emitted as plain bracket lists and routes
        // Gemma's decoded thought-channel opener into the reasoning stream.
        // The static-prefix cache-hint revision lets Osaurus seed an SSD
        // boundary from the byte-stable leading system prompt even when a
        // mutable DB/tool section later changes inside the same rendered
        // system message.
        //
        // This assertion is a repin tripwire, and it earned its keep: PR #1986
        // shipped titled "(+ vmlx repin)" carrying no repin at all, and the live
        // gate run against that build proved only the osaurus-side change while
        // appearing to bless the engine work too. Note the checked-in pin
        // lives in FOUR files -- Package.swift, OsaurusCore Package.resolved,
        // and both xcworkspace Package.resolved files. Miss one and a release
        // surface resolves a revision nobody proved. OsaurusEvals resolves
        // this manifest transitively and its local Package.resolved is ignored.
        let expectedRuntimeHardenedRevision = "0fc35af61ea9f935d6a1eff5e2a34fd86ae4bae5"
        let manifestRevision = try Self.vmlxPinRevision(in: manifest)
        let coreResolvedRevision = try Self.vmlxPinRevision(in: coreResolved)
        let workspaceRevision = try Self.vmlxPinRevision(in: workspaceResolved)
        let appRevision = try Self.vmlxPinRevision(in: appResolved)
        #expect(manifestRevision == coreResolvedRevision)
        #expect(manifestRevision == workspaceRevision)
        #expect(manifestRevision == appRevision)
        #expect(
            manifestRevision == expectedRuntimeHardenedRevision,
            "Osaurus must consume the required vmlx-swift revision 77020098 for integrated MiniMax-M3.1/DSpark, SSD-only prefix reuse, near-end cold-prefill captures, truthful pending-disk receipts, request-sized SSM replay and throwing SSM companion materialization, serialized tokenizer contracts, checked text-prefill error propagation and declared bundle thinking/effort defaults, on top of the LFM3 text, vision, video and speech-input runtime, native audio text-stop handling and existing runtime hardening. An internally-consistent older pin is still not wired"
        )
        #expect(manifest.contains("https://github.com/osaurus-ai/vmlx-swift"))
        #expect(!manifest.contains("https://github.com/osaurus-ai/vmlx-swift-lm"))
        #expect(!manifest.contains("https://github.com/osaurus-ai/mlx-swift"))
        #expect(!manifest.contains("https://github.com/osaurus-ai/swift-transformers"))
        #expect(!manifest.contains("https://github.com/osaurus-ai/Jinja.git"))
        #expect(manifest.contains(".product(name: \"MLX\", package: \"vmlx-swift\")"))
        #expect(manifest.contains(".product(name: \"MLXLLM\", package: \"vmlx-swift\")"))
        #expect(manifest.contains(".product(name: \"MLXVLM\", package: \"vmlx-swift\")"))
        #expect(manifest.contains(".product(name: \"MLXLMCommon\", package: \"vmlx-swift\")"))
        #expect(manifest.contains(".product(name: \"VMLXTokenizers\", package: \"vmlx-swift\")"))
        #expect(manifest.contains(".product(name: \"VMLXJinja\", package: \"vmlx-swift\")"))
    }

    @Test("new model loads forward caller cancellation into loader task")
    func modelRuntimeNewLoadsCancelUnderlyingLoaderTask() throws {
        let source = try Self.source("Services/ModelRuntime.swift")
        let taskStart = try #require(source.range(of: "let task = Task<SessionHolder, Error>"))
        let taskStore = try #require(
            source.range(of: "loadingTasks[name] = LoadingTaskRecord(")
        )
        let success = try #require(
            source.range(
                of: "let published = try await finishLoadedContainer",
                range: taskStore.upperBound ..< source.endIndex
            )
        )
        let loadBody = String(source[taskStart.lowerBound ..< success.lowerBound])

        #expect(loadBody.contains("withTaskCancellationHandler"))
        #expect(loadBody.contains("try await task.value"))
        #expect(loadBody.contains("onCancel:"))
        #expect(loadBody.contains("cancelLoadingTask(name: name, loadID: loadID)"))
        #expect(source.contains("private func cancelLoadingTask(name: String, loadID: UInt64) async"))
        #expect(source.contains("await cancelAndDrainLoadingTasks([(name, record)]"))
    }

    @Test("cancelled cold load is unloaded before stream setup")
    func cancelledColdLoadUnloadsBeforeStreamSetup() throws {
        let source = try Self.source("Services/ModelRuntime.swift")
        let loadDone = try #require(source.range(of: #"trace?.mark("load_container_done")"#))
        let streamSetup = try #require(
            source.range(
                of: "let buildChat:",
                range: loadDone.upperBound ..< source.endIndex
            )
        )
        let postLoadWindow = String(source[loadDone.lowerBound ..< streamSetup.lowerBound])
        // Graph preparation now pins before returning. A cancelled request must release that
        // pin before attempting the same cold-load cleanup; no producer may start in between.
        #expect(postLoadWindow.contains("await ModelLease.shared.release(modelName)"))
        let preparationStart = try #require(source.range(of: "private func prepareContainer("))
        let preparationEnd = try #require(source.range(of: "private func loadContainer("))
        let preparation = String(source[preparationStart.lowerBound ..< preparationEnd.lowerBound])
        #expect(preparation.contains("await ModelLease.shared.acquire(name)"))
        #expect(preparation.contains("guard modelCache[name] === holder"))
        #expect(preparation.contains("await ModelLease.shared.release(name)"))
        let returnedLoad = try #require(preparation.range(of: "let holder = try await loadContainer("))
        let acquiredLease = try #require(preparation.range(of: "await ModelLease.shared.acquire(name)"))
        #expect(!preparation[returnedLoad.upperBound ..< acquiredLease.lowerBound].contains("Task.checkCancellation"),
            "A published holder must reach post-load cancellation cleanup, never be orphaned by a throw before its lease")

        #expect(postLoadWindow.contains("if Task.isCancelled"))
        #expect(postLoadWindow.contains("await ModelResidencyManager.shared.cancel(modelName: modelName)"))
        #expect(postLoadWindow.contains("if shouldReportModelLoad"))
        #expect(postLoadWindow.contains("await unload(name: modelName)"))
        #expect(postLoadWindow.contains("throw CancellationError()"))
    }

    @Test("DSV4 renderer checklist keeps invalid generic flags out of CLI preview")
    func dsv4RendererChecklistTracksInvalidGenericFlags() throws {
        let switchDoc = try Self.source("../../docs/VMLX_SWIFT_SINGLE_PACKAGE_SWITCH_2026_05_18.md")
        let runtimeDoc = try Self.source("../../docs/INFERENCE_RUNTIME.md")
        let liveMatrix = try Self.source("../../docs/VMLX_SWIFT_OSAURUS_LIVE_MATRIX_2026_05_18.md")

        for required in [
            "native DSV4 cache copy",
            "SWA+CSA+HSA",
            "DeepseekV4Cache",
            "block-size control is fixed/disabled at 256",
            "generic KV q4/q8 controls are disabled",
            "pool quant state is visible",
            "JIT is disabled",
            "generation defaults shown in the UI come from model metadata",
        ] {
            #expect(switchDoc.contains(required), "missing DSV4 renderer requirement: \(required)")
        }

        for required in [
            "native DSV4 cache copy present",
            "block size fixed/disabled at 256",
            "generic KV q4/q8 disabled",
            "pool quant visible",
            "JIT disabled",
            "generation defaults shown from `generation_config.json` / `jang_config.json` metadata",
        ] {
            #expect(liveMatrix.contains(required), "missing live matrix DSV4 renderer requirement: \(required)")
        }

        for invalidFlag in [
            "--kv-cache-quantization",
            "--enable-jit",
            "--is-mllm",
            "--speculative-model",
        ] {
            #expect(switchDoc.contains(invalidFlag))
            #expect(runtimeDoc.contains(invalidFlag))
            #expect(liveMatrix.contains(invalidFlag))
        }

        #expect(switchDoc.contains("fake sampler clamps"))
        #expect(switchDoc.contains("forced repetition penalties"))
        #expect(switchDoc.contains("Forced behavior cleanup is part of the switch"))
        #expect(switchDoc.contains("forced `</think>` close"))
        #expect(switchDoc.contains("token/logit shaping"))
        #expect(switchDoc.contains("generic cache"))
    }

    @Test("vmlx switch does not commit PR1147 live-gate artifacts")
    func vmlxSwitchDoesNotCommitPR1147LiveGateArtifacts() throws {
        let repoRoot = Self.packageRoot()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bannedRelativePaths = [
            "docs/internal/live-gates",
            "scripts/pr1147_collect_bundle_census.py",
            "scripts/pr1147_http_route_probe.py",
            "scripts/pr1147_keychain_safe_app_launch.sh",
            "scripts/pr1147_live_sequence_probe.py",
            "scripts/tests/test_pr1147_live_sequence_probe.py",
        ]

        for relativePath in bannedRelativePaths {
            let url = repoRoot.appendingPathComponent(relativePath)
            #expect(
                !FileManager.default.fileExists(atPath: url.path),
                "\(relativePath) is a private PR1147 live-gate artifact and must not be committed"
            )
        }
    }

    @Test("SwiftPM graph keeps vmlx inference modules unshadowed")
    func swiftPMGraphUsesConsolidatedVMLXRuntime() throws {
        let manifest = try Self.source("Package.swift")
        let workspaceMirrors = try Self.source(
            "../../osaurus.xcworkspace/xcshareddata/swiftpm/configuration/mirrors.json"
        )
        let appProjectMirrors = try Self.source(
            "../../App/osaurus.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration/mirrors.json"
        )
        let contributing = try Self.source("../../docs/CONTRIBUTING.md")

        let tokenizerLoader = try Self.source(
            "Services/ModelRuntime/SwiftTransformersTokenizerLoader.swift"
        )
        let jinjaTests = try Self.source("Tests/Service/JinjaTemplateCompatibilityTests.swift")
        let acknowledgements = try Self.source("../../App/osaurus/Acknowledgements.json")
        let acknowledgementFallback = try Self.source("Views/Management/AcknowledgementsView.swift")
        let acknowledgementGenerator = try Self.source("../../scripts/release/generate_acknowledgements.py")

        #expect(!manifest.contains("vmlxRuntimeModuleAliases"))
        #expect(!manifest.contains("moduleAliases:"))
        #expect(manifest.contains("https://github.com/mattt/eventsource.git"))
        #expect(manifest.contains("traits: [.trait(name: \"AsyncHTTPClient\")]"))
        #expect(!manifest.contains("https://github.com/ibireme/yyjson.git"))
        #expect(manifest.contains(".product(name: \"MCP\", package: \"swift-sdk\")"))
        #expect(manifest.contains(".product(name: \"VecturaKit\", package: \"VecturaKit\")"))
        #expect(tokenizerLoader.contains("import VMLXTokenizers"))
        #expect(!tokenizerLoader.contains("import Tokenizers"))
        #expect(jinjaTests.contains("import VMLXJinja"))
        #expect(!jinjaTests.contains("import Jinja"))

        for mirrors in [workspaceMirrors, appProjectMirrors] {
            #expect(mirrors.contains("\"original\" : \"https://github.com/huggingface/swift-transformers\""))
            #expect(mirrors.contains("\"original\" : \"https://github.com/huggingface/swift-transformers.git\""))
            #expect(mirrors.contains("\"mirror\" : \"https://github.com/osaurus-ai/swift-transformers\""))
            #expect(mirrors.contains("\"original\" : \"https://github.com/huggingface/swift-jinja\""))
            #expect(mirrors.contains("\"original\" : \"https://github.com/huggingface/swift-jinja.git\""))
            #expect(mirrors.contains("\"mirror\" : \"https://github.com/osaurus-ai/Jinja.git\""))
            #expect(!mirrors.contains("vmlx-swift"))
            #expect(!mirrors.contains("/Users/eric/vmlx-swift"))
        }

        #expect(contributing.contains("single consolidated `vmlx-swift` pin"))
        #expect(contributing.contains("prefixed inside `vmlx-swift`"))
        #expect(contributing.contains("Keep the two mirror files in sync"))

        for generatedText in [acknowledgements, acknowledgementFallback, acknowledgementGenerator] {
            #expect(generatedText.contains("vmlx-swift"))
            #expect(!generatedText.contains("mlx-swift-lm"))
            #expect(!generatedText.contains("\"identity\": \"mlx-swift\""))
        }
        #expect(acknowledgementGenerator.contains("script_dir.parent.parent"))
    }

    @Test("Current runtime docs name consolidated vmlx-swift package")
    func currentRuntimeDocsDoNotTeachOldPackageGraph() throws {
        for docPath in [
            "../../docs/OpenAI_API_GUIDE.md",
            "../../docs/FEATURES.md",
            "../../docs/DEVELOPER_TOOLS.md",
            "../../docs/MODEL_COMPATIBILITY_RESEARCH.md",
            "../../docs/MODEL_IDLE_RESIDENCY_SPEC.md",
            "../../docs/INFERENCE_RUNTIME.md",
        ] {
            let doc = try Self.source(docPath)
            #expect(!doc.contains("vmlx-swift-lm"), "\(docPath) still names the retired direct inference package")
        }
    }

    @Test("Current runtime source comments name consolidated vmlx-swift package")
    func currentRuntimeSourcesDoNotTeachOldPackageGraph() throws {
        for relativePath in [
            "Package.swift",
            "AppDelegate.swift",
        ] {
            let source = try Self.source(relativePath)
            #expect(
                !source.contains("vmlx-swift-lm"),
                "\(relativePath) still names the retired direct inference package"
            )
            #expect(
                !source.contains("mlx-swift-lm"),
                "\(relativePath) still names the retired direct inference package"
            )
        }

        for relativePath in [
            "Models",
            "Services",
            "Utils",
            "Views",
            "Managers",
        ] {
            for url in try Self.swiftFiles(under: relativePath) where !url.path.contains("/.build/") {
                let source = try String(contentsOf: url, encoding: .utf8)
                #expect(
                    !source.contains("vmlx-swift-lm"),
                    "\(url.path) still names the retired direct inference package"
                )
                #expect(
                    !source.contains("mlx-swift-lm"),
                    "\(url.path) still names the retired direct inference package"
                )
            }
        }
    }

    @Test("Osaurus source does not import unvendored tokenizer or template modules")
    func osaurusSourceUsesVMLXPrefixedTokenizerAndTemplateModules() throws {
        let disallowedImports = [
            "import Tokenizers",
            "import Jinja",
            "import Hub",
            "import Transformers",
        ]

        for url in try Self.swiftFiles(under: ".") where !url.path.contains("/.build/") {
            let source = try String(contentsOf: url, encoding: .utf8)
            for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                #expect(
                    !disallowedImports.contains(trimmed),
                    "\(url.path) imports \(trimmed); use the VMLX-prefixed products from vmlx-swift"
                )
            }
        }
    }

    /// Lock the post-generation SSM re-derive opt-out. vmlx defaults
    /// `enableSSMReDerive=true`. Pre-`b9da180` this ran a FULL second
    /// prefill BEFORE yielding `.info` (the Ling stuck-before-end
    /// symptom). vmlx pin `b9da180` reordered the pass to run AFTER
    /// `.info`, fixing the stream-stays-open UX. Keep this default on so
    /// hybrid SSM/linear-attention cache rows have their companion state
    /// rederived and stored by default instead of silently falling back to
    /// KV-only reuse.
    @Test("CacheCoordinatorConfig enables SSM re-derive for automatic hybrid cache reuse")
    func cacheConfigEnablesSSMReDerive() throws {
        // Ownership moved from `ModelRuntime.buildCacheCoordinatorConfig`
        // (which now delegates to `VMLXServerRuntimeSettings.cacheCoordinatorConfig`)
        // to `ServerRuntimeSettingsStore.migratedFromLegacy`. The
        // migrated default seeds `enableSSMReDerive: true` so Osaurus does
        // not default hybrid models into KV-only cache reuse.
        let store = try Self.source("Models/Configuration/ServerRuntimeSettingsStore.swift")

        #expect(
            store.contains("enableSSMReDerive: true"),
            "ServerRuntimeSettingsStore.migratedFromLegacy must seed enableSSMReDerive=true for automatic hybrid cache reuse"
        )
        #expect(
            store.contains("liveKVCodec: .engineSelected"),
            "ServerRuntimeSettingsStore.migratedFromLegacy must preserve the engine-selected native-KV default"
        )
        #expect(
            store.contains("pagedKV: VMLXPagedKVCacheSettings(\n                enabled: false"),
            "ServerRuntimeSettingsStore.migratedFromLegacy must keep paged RAM KV off by default"
        )
        #expect(
            store.contains("shouldRepairPagedCacheDefault"),
            "ServerRuntimeSettingsStore must repair stale persisted paged-cache default files to off"
        )
        #expect(
            store.contains("shouldMigrateLegacyLiveKVCodecToEngineSelected")
                && store.contains("return cache.liveKVCodec == .none"),
            "Legacy live-KV migration must only upgrade untouched `.none` configs and never overwrite explicit `.native` or quantized choices"
        )
        #expect(
            store.contains("Engine-selected live KV stays native/fp16 for every"),
            "ServerRuntimeSettingsStore must document that engine-selected keeps TurboQuant off by default"
        )
        #expect(
            store.contains("shouldRepairLegacyCacheDefaults"),
            "ServerRuntimeSettingsStore must still repair stale persisted hybrid cache companion defaults"
        )
        let runtime = try Self.source("Services/ModelRuntime.swift")
        #expect(
            runtime.contains("shouldUseTurboQuantByDefault"),
            "ModelRuntime must own the engine-selected TurboQuant gate"
        )
        // POLICY (2026-06-12): TurboQuant KV is never auto-enabled for ANY
        // family. shouldUseTurboQuantByDefault must unconditionally return
        // false so engineSelected resolves to native fp16 everywhere; the
        // per-step compress/decompress tax regresses decode across families
        // (Gemma 26B-A4B -42%, 12B -29%). TQ is opt-in only via explicit
        // liveKVCodec=turboQuant.
        #expect(
            runtime.contains("Eric directive 2026-06-12")
                && runtime.contains("TurboQuant KV is NEVER enabled")
                && runtime.contains("liveKVCodec=turboQuant"),
            "shouldUseTurboQuantByDefault must document and enforce the blanket TurboQuant-off-by-default policy"
        )
        // The function must NOT reintroduce a family/topology branch that can
        // return true (which is what silently force-enabled TurboQuant before).
        #expect(
            !runtime.contains("return cacheTopology.kvLayerCount > 0")
                && !runtime.contains("return ModelFamilyNames.isMiniMaxFamily(modelName)"),
            "shouldUseTurboQuantByDefault must not auto-select TurboQuant for full-KV families (MiniMax) or KV-bearing topologies"
        )
        let mlxService = try Self.source("Services/Inference/MLXService.swift")
        #expect(
            mlxService.contains("Step 3.7 tool parsing/template selection is owned by the pinned")
                && mlxService.contains("refresh: true")
                && !mlxService.contains("Step 3.7 currently runs through vMLX's Step text runtime"),
            "Media policy must inspect actual bundle evidence; Step tool/parser handling stays unchanged"
        )
    }

    @Test("Runtime cache telemetry keeps paged-prefix and disk-L2 counters separate")
    func cacheTelemetryDoesNotFoldDiskL2IntoPrefixCounters() throws {
        let httpHandler = try Self.source("Networking/HTTPHandler.swift")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(httpHandler.contains(#""paged_cache""#))
        #expect(httpHandler.contains(#""requires_paged_boundary_companion""#))
        #expect(httpHandler.contains(#""block_disk_store""#))
        #expect(httpHandler.contains(#""disk_l2_hits""#))
        #expect(httpHandler.contains(#""current_payload_bytes""#))
        #expect(httpHandler.contains(#""current_entry_count""#))
        #expect(httpHandler.contains(#""store_skips""#))
        #expect(httpHandler.contains(#""evictions""#))
        #expect(httpHandler.contains(#""prefix_hits""#))
        #expect(httpHandler.contains(#""companion_cache""#))
        #expect(httpHandler.contains(#""zaya_cca_disk_payload_restore""#))
        #expect(httpHandler.contains(#""zaya_cca_disk_payload_hits""#))
        #expect(httpHandler.contains(#"let hasSSMCompanion = companionKinds.contains("companion=ssm")"#))
        #expect(httpHandler.contains("if hasSSMCompanion"))
        #expect(!httpHandler.contains(#""zaya_cca_companion_cache""#))
        #expect(!httpHandler.contains(#""zaya_cca_companion_hits""#))
        #expect(httpHandler.contains(#""cache_topology""#))
        #expect(httpHandler.contains("hybrid_pool_layer_count"))
        #expect(httpHandler.contains("zaya_cca_layer_count"))
        #expect(httpHandler.contains("requires_disk_backed_restore"))
        #expect(!httpHandler.contains(#"aggregate["prefix_hits", default: 0] += diskStats.hits"#))
        #expect(!httpHandler.contains(#"aggregate["prefix_misses", default: 0] += diskStats.misses"#))

        #expect(adapter.contains("diskL2Hits += diskStats.hits"))
        #expect(adapter.contains("diskL2Misses += diskStats.misses"))
        #expect(!adapter.contains("prefixHits += diskStats.hits"))
        #expect(!adapter.contains("prefixMisses += diskStats.misses"))

        let cacheSection = try Self.source("Views/Settings/ServerSettings/CacheSection.swift")
        #expect(cacheSection.contains(#"isOn: $draft.cache.blockDisk.enabled"#))
        #expect(cacheSection.contains(#"value: $draft.cache.blockDisk.directory"#))
        #expect(!cacheSection.contains(#"isOn: $draft.cache.legacyDisk.enabled"#))
        #expect(!cacheSection.contains(#"value: $draft.cache.legacyDisk.directory"#))
        #expect(cacheSection.contains("Works with paged RAM cache off"))
        #expect(cacheSection.contains("SSD cache can still restore prefixes"))
        #expect(!cacheSection.contains("Required for cross-request sharing"))
    }

    @Test("chat-composed static prompt prefix reaches local MLX as a runtime-only cache hint")
    func chatComposedStaticPromptPrefixReachesLocalMLXCacheHint() throws {
        let api = try Self.source("Models/API/OpenAIAPI.swift")
        let context = try Self.source("Services/Inference/InferenceRequestContext.swift")
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        let chatWarmup = try Self.source("Services/Chat/ChatSessionWarmup.swift")
        let warmupController = try Self.source("Services/Chat/ChatWarmupController.swift")
        let httpHandler = try Self.source("Networking/HTTPHandler.swift")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(context.contains("var cacheStableSystemPrefix: String? = nil"))
        #expect(api.contains("get { inferenceContext.cacheStableSystemPrefix }"))
        #expect(api.contains("set { inferenceContext.cacheStableSystemPrefix = newValue }"))
        #expect(api.components(separatedBy: "copy.inferenceContext = inferenceContext").count - 1 == 2)
        #expect(!api.contains("case cacheStableSystemPrefix"))
        #expect(chatEngine.contains("cacheStableSystemPrefix: request.context.cacheStableSystemPrefix"))
        #expect(chatView.contains("req.context.cacheStableSystemPrefix ="))
        #expect(chatView.contains("finalReq.context.cacheStableSystemPrefix ="))
        #expect(chatView.contains("self.isRemoteAgentTarget ? nil : context.staticPrefix"))
        // Lazy loading: no chat warm-up request exists any more; the real
        // send (above) is the only chat producer of the stable-prefix hint.
        #expect(!chatWarmup.contains("cacheStableSystemPrefix"))
        #expect(!warmupController.contains("cacheStableSystemPrefix"))
        #expect(httpHandler.contains("enriched.cacheStableSystemPrefix = composed.staticPrefix"))
        #expect(adapter.contains("cacheStableSystemPrefix: buildRawPrompt == nil"))
        #expect(adapter.contains("cacheStableSystemPrefix: cacheStableSystemPrefix"))
        #expect(!adapter.contains(#""cacheStableSystemPrefix""#))
    }

    @Test("context pressure never injects the legacy task-abandonment notice")
    func contextPressureDoesNotInjectWrapUp() throws {
        // The old notice made a real bulk-file task stop after its first
        // read. Context pressure belongs to compaction, not an instruction
        // to abandon work, even when history ends in a completed tool batch.
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        let loop = try Self.source("Services/Chat/AgentToolLoop.swift")
        #expect(!chatView.contains("contextNearLimitNotice"))
        #expect(!chatView.contains("tokenBudgetNoticeFired"))
        #expect(!loop.contains("Wrap up the current work and provide a summary."))
    }

    @Test("tool-loop LLM compaction precedes deterministic history trimming")
    func toolLoopCompactionPrecedesTrimming() throws {
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        let start = try #require(chatView.range(of: "buildMessages: { notices in"))
        let hook = String(chatView[start.lowerBound...])
        let compaction = try #require(hook.range(of: "try await self.compactBeforeToolContinuation("))
        let trimming = try #require(hook.range(of: "trimPreservingSystemPrefixReportingOverflow("))
        #expect(compaction.lowerBound < trimming.lowerBound)
    }

    @Test("Cache topology changes reload models while size changes refresh resident caps")
    func cacheSettingsChangesClearLoadedModelRuntime() throws {
        let controller = try Self.source("Networking/ServerController.swift")

        #expect(controller.contains("loadedModelRuntimeInputsRequireRefresh"))
        #expect(controller.contains("previous.cache.requiresModelReload(comparedTo: next.cache)"))
        #expect(controller.contains("await ModelRuntime.shared.refreshDiskCacheCaps()"))
        #expect(controller.contains("previous.memorySafety != next.memorySafety"))
        #expect(controller.contains("previous.multimodal != next.multimodal"))
        // Deliberately NOT `previous.mtp != next.mtp` any more: comparing the
        // whole struct evicted every resident model for a per-request depth
        // change. Only load-affecting MTP fields (mode off<->on, the DFlash 2
        // drafter) force the refresh; depth re-resolves per request.
        #expect(controller.contains("mtpLoadInputsChanged(previous: previous.mtp, next: next.mtp)"))
        #expect(controller.contains("(previous.mode == .off) != (next.mode == .off)"))
        #expect(controller.contains("await ModelRuntime.shared.clearAll()"))
    }

    @Test("Context and KV settings have one editable owner and report saved versus active policy")
    func contextAndKVSettingsHaveOneTruthfulOwner() throws {
        let chat = try Self.source("Views/Settings/ChatSettingsView.swift")
        let cache = try Self.source(
            "Views/Settings/ServerSettings/CacheSection.swift"
        )
        let memorySafety = try Self.source(
            "Views/Settings/ServerSettings/MemorySafetySection.swift"
        )
        let tab = try Self.source(
            "Views/Settings/ServerSettingsTabContent.swift"
        )
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let http = try Self.source("Networking/HTTPHandler.swift")

        #expect(!chat.contains(#"label: "Context Length""#))
        #expect(!chat.contains("tempChatContextLength"))
        // The default agent's per-response output cap moved to Settings →
        // Orchestrator; it must keep disclaiming that it is not the context
        // window or KV retention.
        let orchestrator = try Self.source(
            "Views/Settings/OrchestratorSettingsView.swift"
        )
        #expect(
            orchestrator.contains(#"label: "Max Output Tokens""#)
        )
        #expect(
            orchestrator.contains(
                "This is not the model context window or KV retention."
            )
        )
        #expect(
            cache.contains(
                #"label: "Unknown-Model Metadata Fallback (tokens)""#
            )
        )
        #expect(
            cache.contains(
                #"label: "KV Retention Override (tokens)""#
            )
        )
        #expect(cache.contains("Usable Conversation Budget"))
        #expect(cache.contains("Active Loaded Policy"))
        #expect(cache.contains("$draft.cache.defaultMaxKVSize"))
        #expect(!memorySafety.contains("$draft.memorySafety.customDefaultMaxKVSize"))
        #expect(tab.contains("requiresModelReload"))
        #expect(tab.contains("unloadedModelCount"))
        #expect(runtime.contains("activeCachePolicy"))
        #expect(http.contains(#""active_cache_policy""#))
        #expect(http.contains(#""context_policy""#))
        #expect(http.contains(#""metadata_fallback_tokens""#))
        #expect(http.contains(#""resolved_kv_retention_tokens""#))
    }

    @Test("Server settings concurrency UI exposes only runtime-wired controls")
    func serverSettingsConcurrencyUIExposesOnlyRuntimeWiredControls() throws {
        let tab = try Self.source("Views/Settings/ServerSettingsTabContent.swift")
        let concurrency = try Self.source("Views/Settings/ServerSettings/ConcurrencySection.swift")
        let store = try Self.source(
            "Models/Configuration/ServerRuntimeSettingsStore.swift"
        )

        guard let restartStart = tab.range(of: "private var pendingRestart: Bool"),
            let restartEnd = tab.range(
                of: "private var hasUnsavedChanges: Bool",
                range: restartStart.lowerBound ..< tab.endIndex
            )
        else {
            Issue.record("Could not locate pendingRestart in ServerSettingsTabContent.swift")
            return
        }
        let pendingRestart = tab[restartStart.lowerBound ..< restartEnd.lowerBound]
        #expect(!pendingRestart.contains("concurrency.maxConcurrentSequences"))

        #expect(concurrency.contains("`maxConcurrentSequences` hot-resizes"))
        #expect(concurrency.contains("pins each local model to one active job"))
        #expect(concurrency.contains("Concurrent Sessions"))
        #expect(concurrency.contains("Shared with the Orchestrator's and every agent's Max local subagents at once"))
        #expect(concurrency.contains("SpawnBatchConcurrencyContract.bounds"))
        #expect(concurrency.contains("Continuous Batching"))
        #expect(concurrency.contains("Prompt Prefill Chunk Size"))
        #expect(!concurrency.contains("Planned Batching Controls"))
        #expect(!concurrency.contains("Prefill Batch Size"))
        #expect(!concurrency.contains("Completion Batch Size"))
        #expect(!concurrency.contains("SMELT Mode"))
        #expect(!concurrency.contains("$draft.concurrency.prefillBatchSize"))
        #expect(!concurrency.contains("$draft.concurrency.completionBatchSize"))
        #expect(!concurrency.contains("$draft.concurrency.smeltMode"))
        #expect(store.contains("canonical.concurrency.smeltMode = .disabled"))
        #expect(concurrency.contains("if trimmed.isEmpty"))
        #expect(concurrency.contains("draft.concurrency.maxConcurrentSequences = nil"))
    }

    @Test("Tools settings panel separates wired parser overrides from planned host bridges")
    func toolsSettingsPanelSeparatesWiredParserOverridesFromPlannedHostBridges() throws {
        let toolsSection = try Self.source("Views/Settings/ServerSettings/ToolsTemplatesSection.swift")
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(toolsSection.contains("status: .partial"))
        #expect(!toolsSection.contains("status: .engineReady"))
        #expect(toolsSection.contains("Parser overrides are applied at model load"))
        #expect(toolsSection.contains("Applied by vmlx at local model load"))
        #expect(toolsSection.contains("Implicit tool-choice policy is persisted only"))
        #expect(toolsSection.contains("MCP config-file override is persisted only"))
        #expect(toolsSection.contains("Custom chat templates are persisted only"))

        #expect(runtime.contains("resolvedModelConfiguration("))
        #expect(runtime.contains("ServerRuntimeSettingsStore.snapshot()"))
    }

    @Test("Server model-load cache setup uses loaded vmlx topology, not only name heuristics")
    func modelLoadCacheSetupUsesLoadedVMLXTopologySnapshot() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(runtime.contains("await holder.container.cacheTopologySnapshot()"))
        #expect(runtime.contains("cacheTopology: cacheTopology"))
        #expect(runtime.contains("await holder.container.enableCachingAsync(config: cacheConfig)"))
        #expect(!runtime.contains("holder.container.enableCaching(config: cacheConfig)"))
        #expect(!runtime.contains("holder.container.cacheCoordinator?.setHybrid(true)"))
    }

    @Test("Flexible model residency respects load-time memory budget")
    func flexibleModelResidencyEvictsBeforeOversizedLoads() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let serverConfig = try Self.source("Models/Configuration/ServerConfiguration.swift")
        let runtimeSettings = try Self.source("Models/Configuration/ServerRuntimeSettingsStore.swift")

        #expect(runtime.contains("flexibleResidentBudgetBytes"))
        #expect(serverConfig.contains("defaultModelLoadRAMSoftThreshold"))
        #expect(serverConfig.contains("defaultModelLoadRAMHardThreshold"))
        #expect(runtimeSettings.contains("modelLoadRAMThresholds("))
        #expect(runtime.contains("unloadForFlexibleResidentBudget"))
        #expect(runtime.contains("policy == .manualMultiModel"))
        #expect(runtime.contains("flexible budget eviction"))
        #expect(runtime.contains("incomingWeightsSizeBytes"))
    }

    /// Lock the `.engineShutdown` evict-and-rebuild path. If
    /// `BatchEngine.updateMaxBatchSize(_:)` throws `engineShutdown`
    /// (the cached engine has been torn down between calls), the
    /// adapter MUST evict the dead handle and rebuild — leaving it in
    /// `coalescer.values` would loop forever, contradicting the
    /// "coalescer rebuilds on next first-fetch" doc claim.
    @Test("MLXBatchAdapter handles BatchEngine.updateMaxBatchSize engineShutdown by evicting + rebuilding")
    func mlxBatchAdapterEvictsAndRebuildsOnEngineShutdown() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(
            adapter.contains("BatchEngineConfigurationError.engineShutdown"),
            "Registry.engine(...) must catch BatchEngineConfigurationError.engineShutdown specifically — a generic catch loses the eviction signal and the dead engine stays in the coalescer forever"
        )
        #expect(
            adapter.contains("evicting and rebuilding at maxBatchSize"),
            "The eviction log line must be present so future debug sessions can confirm the dead-engine path was taken"
        )
        // Eviction goes through the coalescer's dispose variant so the
        // tombstone protects racers from building on a half-shut-down
        // engine. The exact call shape is what locks the discipline.
        #expect(
            adapter.contains("await coalescer.remove(modelName) { engine in"),
            "Eviction must call `coalescer.remove(_:dispose:)` so the tombstone stays alive across the defensive `engine.shutdown()` call (mirrors the shutdownEngine path)"
        )
        // After eviction, recurse so the next first-fetch builds fresh.
        #expect(
            adapter.contains("return await self.engine("),
            "Post-eviction must recurse into engine(...) so the rebuild lands through the coalescer's first-fetch path"
        )
    }

    /// With the default `maxBatchSize == 1`, vmlx can use its solo
    /// TokenIterator-backed fast path. Osaurus must not let a second solo
    /// request run prompt tokenization / `MLXArray.asArray(...)` while that
    /// decode is still active. Osaurus must release the solo lease only after
    /// the upstream stream completes, never from one event's relative order;
    /// otherwise a second request can enter `prepareInput` while the first one
    /// is still draining GPU or cache work.
    @Test("MLXBatchAdapter gates solo generation and propagates stream cancellation")
    func mlxBatchAdapterGatesSoloGenerationAndCancelsProducer() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(adapter.contains("actor SoloGenerationGate"))
        #expect(adapter.contains("maxBatchSize == 1"))
        #expect(adapter.contains("acquireSoloLease"))
        #expect(adapter.contains("await soloLease.release()"))
        #expect(
            adapter.contains("lmInput.text.tokenIds")
                && adapter.contains("?? MLXCacheIOLock.withSerializedMLXCacheIO")
                && adapter.contains("lmInput.text.tokens.asArray(Int.self)"),
            "prompt token extraction must use vmlx's CPU tokenIds when available and fall back to the serialized MLX readback only for legacy processors"
        )
        #expect(
            adapter.contains("post-generation disk-cache store")
                && adapter.contains("for await event in upstream")
                && adapter.contains("terminalInfo = event")
                && adapter.contains("await onEngineDrained()")
                && adapter.contains("if let terminalInfo {")
                && adapter.contains("continuation.yield(terminalInfo)")
                && adapter.contains("continuation.finish()"),
            "adapter must hold terminal info until vmlx, cache persistence, and allocator teardown have drained, so an immediate follow-up cannot overlap the prior allocator window"
        )
        #expect(
            adapter.contains("continuation.onTermination = { @Sendable _ in")
                && adapter.contains("producerTask.cancel()"),
            "adapter stream termination must cancel the producer so UI Stop reaches vmlx's upstream AsyncStream termination handler"
        )
        #expect(
            adapter.contains("await engine.cancelActiveSoloGenerationAndWait()"),
            "adapter cancellation must explicitly cancel and await the underlying vmlx solo producer before releasing its gate"
        )
        #expect(
            !adapter.contains("toolEarlyStopRequested")
                && !adapter.contains("if case .toolCall = event, soloLease != nil"),
            "the first parsed call must not stop solo decoding and erase later calls in the same response"
        )
    }

    @Test("chat classifies tool rejection as errored cleanup")
    func chatClassifiesToolRejectionAsErroredCleanup() throws {
        let chat = try Self.source("Views/Chat/ChatView.swift")
        let marker = try #require(chat.range(of: "if runResult.exit == .toolRejected"))
        let cleanup = try #require(chat.range(of: "completeRunCleanup()"))
        #expect(marker.lowerBound < cleanup.lowerBound || chat[marker.lowerBound...].contains("lastStreamError"))

        let end =
            chat.range(
                of: "if runResult.exit == .overBudget",
                range: marker.upperBound ..< chat.endIndex
            )?.lowerBound ?? chat.endIndex
        let block = String(chat[marker.lowerBound ..< end])
        #expect(block.contains("lastStreamError = \"Tool call failed.\""))
        #expect(block.contains("hidden completed-transcript warm-up"))
    }

    /// The terminal `.info` event carries stopReason, token counts, and
    /// `unclosedReasoning`. Dropping it is exactly how a reasoning-only MiniMax
    /// run can finish with a visible Thinking pane but no "thinking did not
    /// close" diagnostic. Cancellation must not be checked before preserving
    /// `.info` / stats sentinels at any Osaurus stream boundary.
    @Test("Generation stream wrappers preserve terminal info before honoring cancellation")
    func generationWrappersPreserveTerminalInfoBeforeCancellation() throws {
        let mapper = try Self.source("Services/ModelRuntime/GenerationEventMapper.swift")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")

        #expect(
            !mapper.contains(
                "for await event in events {\n                    if Task.isCancelled { break }\n                    switch event"
            ),
            "GenerationEventMapper must switch on `.info` before checking Task.isCancelled, otherwise final stats/unclosedReasoning can be lost"
        )
        #expect(
            !adapter.contains(
                "for await event in upstream {\n                    if Task.isCancelled { break }\n                    continuation.yield(event)\n                }"
            ),
            "MLXBatchAdapter must preserve upstream `.info` before honoring cancellation, otherwise vmlx's final cancelled/length/stop event is dropped"
        )
        #expect(
            adapter.contains(
                "if !Task.isCancelled {\n                        continuation.yield(event)\n                    }"
            ),
            "MLXBatchAdapter must keep draining cancelled upstream streams until `.info`, while suppressing only non-terminal deltas after cancellation"
        )
        #expect(
            !adapter.contains(
                "onCancel: {\n                // The upstream stream is bound to a single request inside\n                // the engine; cancelling the consumer task closes it\n                // cooperatively (engine emits a final `.info(.cancelled)`\n                // and finishes the stream).\n                continuation.finish()\n            }"
            ),
            "MLXBatchAdapter's cancellation handler must not immediately finish the wrapper stream while its producer can still drain vmlx's terminal `.info`"
        )
        #expect(
            !runtime.contains(
                "for try await ev in events {\n                    if Task.isCancelled {\n                        continuation.finish()\n                        return\n                    }\n                    switch ev"
            ),
            "ModelRuntime stream wrappers must encode `.completionInfo` into StreamingStatsHint before honoring cancellation"
        )
        let rawStream = try Self.functionBody("func streamRawText(", in: runtime)
        let terminal = try #require(rawStream.range(of: "if case .completionInfo"))
        let cancellation = try #require(rawStream.range(of: "if Task.isCancelled"))
        #expect(terminal.lowerBound < cancellation.lowerBound)
        #expect(rawStream[terminal.lowerBound ..< cancellation.lowerBound].contains("StreamingStatsHint.encode("))
        #expect(
            !chatEngine.contains(
                "for try await delta in inner {\n                    // Check for task cancellation to allow early termination\n                    if Task.isCancelled"
            ),
            "ChatEngine stream logging wrapper must pass StreamingStatsHint through before honoring cancellation"
        )
    }

    @Test("iteration-cap wrap-up uses the typed chat stream decoder")
    func iterationCapWrapUpCannotLeakStreamingSentinels() throws {
        let chat = try Self.source("Views/Chat/ChatView.swift")
        // The wrap-up stream lives in the nested `streamToolFreeWrapUp`
        // (shared by the iteration-cap exit and the incomplete-work exits);
        // the block under test runs from that function through the cap
        // branch that calls it.
        let start = try #require(
            chat.range(of: "func streamToolFreeWrapUp(notice: String, emptyText: String, failurePrefix: String) async {")
        )
        let end = try #require(
            chat.range(
                of: "} catch is CancellationError {",
                range: start.upperBound ..< chat.endIndex
            )
        )
        let block = String(chat[start.lowerBound ..< end.lowerBound])

        #expect(block.contains("try await processStreamDeltas("))
        #expect(block.contains("assistantTurn = finalTurn"))
        #expect(block.contains("AgentLoopBudget.appendingTransientNotices("))
        #expect(block.contains("AgentToolLoop.iterationCapWrapUpNotice"))
        #expect(block.contains("if runResult.exit == .iterationCapReached && isRunActive(runId)"))
        #expect(block.contains("tools: nil"))
        #expect(!block.contains("let processor = StreamingDeltaProcessor("))
        #expect(!block.contains("processor.receiveDelta(delta)"))
    }

    @Test("ChatEngine honors tool choice none by bypassing local tool dispatch")
    func chatEngineHonorsToolChoiceNoneBypassingLocalToolDispatch() throws {
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")

        #expect(chatEngine.contains("private static func allowsLocalToolDispatch"))
        #expect(chatEngine.contains("if case .some(.none) = toolChoice"))
        #expect(
            chatEngine.contains(
                "if Self.allowsLocalToolDispatch(request.tool_choice),\n                let tools = request.tools"
            ),
            "ChatEngine must not route tool_choice none requests through local streamWithTools just because tool schemas are present."
        )
    }

    @Test("ModelRuntime drops structured tool history when no active tools are routed")
    func modelRuntimeDropsStructuredToolHistoryWithoutActiveTools() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(
            runtime.contains("preserveStructuredToolHistory: !tools.isEmpty"),
            "ModelRuntime must not preserve structured assistant/tool history when the request is routed with no active tool schemas."
        )
        #expect(
            runtime.contains("let toolCalls = preserveStructuredToolHistory ? makeMLXToolCalls(m.tool_calls) : nil"),
            "Assistant tool_calls must be omitted from the MLX template context when structured tool history is disabled."
        )
        #expect(
            runtime.contains("role: .user,\n                            content: \"Tool result: \\(content)\""),
            "Tool-role results should be converted to ordinary text context when structured tool history is disabled, so follow-up answers can use the result without re-entering tool-call mode."
        )
    }

    /// Background prompt-ranking calls can fall back to the active chat model,
    /// but must not apply a synthetic reasoning mode; runtime/model defaults
    /// remain authoritative unless a caller explicitly supplies model options.
    @Test("Background fallback LLM does not force no-think model options")
    func backgroundFallbackLLMDoesNotForceNoThinkOptions() throws {
        let coreModel = try Self.source("Services/Inference/CoreModelService.swift")

        #expect(
            coreModel.contains("modelOptions: [String: ModelOptionValue]"),
            "CoreModelService.generate must provide an internal per-call modelOptions path so background callers can choose non-thinking rails without exposing internal option types as public API"
        )
        #expect(
            coreModel.contains("modelOptions: modelOptions"),
            "CoreModelService.generate must thread modelOptions into GenerationParameters before routing to MLX/remote services"
        )
        #expect(
            coreModel.contains("modelOptions: [:]"),
            "CoreModelService's public generation path must default to no synthetic model options so model generation_config/runtime defaults remain authoritative"
        )
        #expect(
            !coreModel.contains("modelOptions: [\"reasoningEffort\": .string(\"no_think\")]"),
            "CoreModelService must not force no_think for background calls"
        )
    }

    @Test("Thinking control persists semantic thinking state, not raw inverted booleans")
    func thinkingControlPersistsSemanticThinkingState() throws {
        let floatingInput = try Self.source("Views/Chat/FloatingInputCard.swift")
        let modelPicker = try Self.source("Views/Model/ModelPickerView.swift")

        #expect(
            floatingInput.contains("ModelProfileRegistry.thinkingEnabled("),
            "FloatingInputCard's picker Thinking control must derive the effective semantic thinking state from the registry so inverted options like disableThinking do not flip the wrong way"
        )
        let setter = try Self.functionBody(
            "private func persistThinkingOverride(", in: floatingInput
        )
        #expect(setter.contains("guard selectedModel == model else { return }"))
        #expect(setter.contains("updateChatModelControls { $0.chooseThinking(enabled) }"))
        let controls = try Self.source("Models/Chat/ChatModelControls.swift")
        let chooseThinking = try Self.functionBody("mutating func chooseThinking(", in: controls)
        #expect(chooseThinking.contains("enableThinking = enabled"))
        #expect(chooseThinking.contains("reasoningEffort = nil"))
        #expect(
            !setter.contains("saveOptions(") && !setter.contains("updateReasoning(")
                && !setter.contains("ServerController."),
            "The picker must store the semantic choice in its conversation, without rewriting model, agent, or Server defaults"
        )
        #expect(
            !floatingInput.contains("inverted == true ?"),
            "Conversation controls store semantic enableThinking; call sites must not re-implement a legacy profile option's inversion"
        )
        #expect(
            !floatingInput.contains("let current = activeModelOptions[id]?.boolValue ?? false"),
            "The Thinking control must not toggle the raw stored bool directly; that reintroduces first-click explicit no-thinking for inverted profiles"
        )
        #expect(
            !floatingInput.contains("thinkingToggleChip"),
            "The ordinary chat footer must not render a second Thinking toggle; the user-facing switch lives in the model picker's Model Options section"
        )
        #expect(
            modelPicker.contains("Text(\"Model Options\", bundle: .module)"),
            "ModelPickerView must visibly label the per-model option section where Thinking is controlled"
        )
        #expect(
            modelPicker.contains("thinkingOptionRow(thinking)"),
            "The model picker must render the semantic Thinking row in Model Options"
        )
        #expect(
            floatingInput.contains("persistThinkingOverride(enabled, for: model)"),
            "The picker Thinking control must use the conversation's semantic setter"
        )
        let saveDefault = try Self.functionBody("private func saveReasoningAsDefault(", in: floatingInput)
        #expect(
            saveDefault.contains("ChatReasoningDefault.save(") && saveDefault.contains("$0.reasoningEffort = nil"),
            "Only the explicit Save as default action writes a lasting reasoning default, then clears the conversation choice it saved"
        )
        #expect(
            floatingInput.contains("DispatchQueue.main.async { saveReasoningAsDefault(for: model) }"),
            "The save action must defer its write past the popover's own update, like the other picker writes"
        )
    }

    @Test("MLXBatchAdapter image preprocessing preserves media, content order, reasoning, and tool metadata")
    func mlxBatchAdapterPreprocessingPreservesMediaReasoningAndToolMetadata() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        guard let rebuildRange = adapter.range(of: "return MLXLMCommon.Chat.Message(") else {
            Issue.record("Could not find Chat.Message rebuild in MLXBatchAdapter.preprocessImages")
            return
        }
        let rebuild = adapter[rebuildRange.lowerBound...]
            .prefix(while: { $0 != ")" })

        #expect(rebuild.contains("images: processedImages"))
        #expect(rebuild.contains("videos: message.videos"))
        #expect(
            rebuild.contains("audios: message.audios"),
            "preprocessImages must not drop audio inputs before vmlx omni/audio tokenization"
        )
        #expect(
            rebuild.contains("reasoningContent: message.reasoningContent"),
            "preprocessImages must not drop assistant reasoning history before vmlx Jinja templates render message.reasoning_content"
        )
        #expect(rebuild.contains("toolCalls: message.toolCalls"))
        #expect(rebuild.contains("toolCallId: message.toolCallId"))
        #expect(
            rebuild.contains("contentParts: message.contentParts"),
            "preprocessImages must not drop the text/media order that DeepSeek-V4.1 vision and MiMo V2.6 render from"
        )
    }

    @Test("HTTP typed streams preserve usage; legacy boundaries decode stats before filtering sentinels")
    func httpStreamsPreserveStatsHintsBeforeGenericSentinelFilters() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let rawCompletions = try Self.functionBody("private func handleCompletions(", in: handler)
        let compatibility = try Self.source("Services/Inference/ResponsesCompatibilityStream.swift")
        // Raw text completions retain their explicit string boundary. All
        // structured chat routes consume authoritative typed completions.
        let segments = rawCompletions.components(separatedBy: "StreamingToolHint.isSentinel(delta)")
        #expect(segments.count == 3, "Both raw completion modes must filter internal sentinels")
        for segment in segments.dropLast() {
            #expect(
                segment.contains("StreamingInputTokenHint.decode(delta)"),
                "Each HTTP stream writer must preserve prepared prompt usage before filtering metadata"
            )
            #expect(
                segment.contains("StreamingStatsHint.decode(delta)"),
                "Each HTTP stream writer must decode StreamingStatsHint before the generic U+FFFE sentinel filter, otherwise API usage stats and unclosedReasoning are dropped"
            )
        }
        let genericFilter = try #require(compatibility.range(of: "StreamingToolHint.isSentinel(delta)"))
        for decoder in ["StreamingInputTokenHint.decode(delta)", "StreamingStatsHint.decode(delta)"] {
            let decode = try #require(compatibility.range(of: decoder))
            #expect(decode.lowerBound < genericFilter.lowerBound)
        }
        #expect(compatibility.contains("tokenCount: usage.tokenCount"))
        #expect(compatibility.contains("unclosedReasoning: usage.unclosedReasoning"))
        #expect(compatibility.contains("inputTokenCount: usage.inputTokenCount"))
        for signature in [
            "private func handleAgentRunEndpoint(", "private func handleChatCompletions(",
            "private func handleChatNDJSON(", "private func handleOllamaGenerate(",
            "private func handleAnthropicMessagesStreaming(", "private func handleOpenResponsesStreaming(",
        ] {
            let route = try Self.functionBody(signature, in: handler)
            #expect(route.contains("streamResponses(request:"), "\(signature) must use typed inference")
            #expect(route.contains("try accumulator.consume(event)"))
            #expect(route.contains("try accumulator.result()"))
            #expect(route.contains("response.inputTokenCount"))
            #expect(route.contains("response.completion"))
            #expect(!route.contains("StreamingToolHint.isSentinel"), "Typed routes must not reinterpret string sentinels")
        }
    }

    @Test("Agent run endpoint does not stream internal tool sentinels to clients")
    func agentRunEndpointDoesNotStreamInternalToolSentinels() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        guard let start = handler.range(of: "private func handleAgentRunEndpoint("),
            let end = handler.range(
                of: "// MARK: - Dispatch & Task Endpoints",
                range: start.lowerBound ..< handler.endIndex
            )
        else {
            Issue.record("Could not locate handleAgentRunEndpoint in HTTPHandler.swift")
            return
        }

        let agentRun = handler[start.lowerBound ..< end.lowerBound]
        #expect(agentRun.contains("AgentToolLoop.runBatchInParallel"))
        #expect(
            !agentRun.contains("StreamingToolHint.encode(")
                && !agentRun.contains("StreamingToolHint.encodeArgs")
                && !agentRun.contains("StreamingToolHint.encodeDone"),
            "/agents/{id}/run should execute tools server-side and stream only final assistant text, not internal U+FFFE tool sentinels."
        )
        #expect(agentRun.contains("try response.completedAssistantInput()"))
        #expect(agentRun.contains("try batchHistory.begin(assistant)"))
        #expect(agentRun.contains("batchHistory.record(callID: outcome.callId, result: recordedResult)"))
        #expect(agentRun.contains("if let commit = batchHistory.complete([]) { messages.append(contentsOf: commit.messages) }"))
        #expect(agentRun.contains("batchHistory.finish(runExit:"))
        let history = try Self.source("Services/Inference/ResponsesToolBatchHistory.swift")
        #expect(history.contains("var messages: [ChatMessage] { [assistant] + results }"))
        #expect(history.contains("ChatMessage(role: \"tool\", content: results[call.id]"))
    }

    @Test("Agent finalization keeps tool_choice stable post-tool (no prefix-busting downgrade)")
    func agentFinalizationKeepsToolChoiceStablePostTool() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let chatPolicy = try Self.source("Services/Chat/ChatToolChoicePolicy.swift")
        let agentRun = try Self.functionBody("private func handleAgentRunEndpoint(", in: handler)
        let chatView = try Self.source("Views/Chat/ChatView.swift")

        // The obsolete Gemma-QAT post-tool downgrade (flip auto->none) is gone.
        // It stripped the rendered `<tools>` block from the system prefix on the
        // finalization step, shrinking the prompt below the calling step's
        // prefix and forcing a full KV re-prefill. The upstream prose corruption
        // that motivated it is fixed, so tools stay visible and the prefix stays
        // byte-stable across iterations.
        #expect(
            !chatPolicy.contains("finalizingPostToolChoice"),
            "Post-tool tool_choice downgrade must not be reintroduced; it busts the KV prefix."
        )
        #expect(
            !chatPolicy.contains("gemma-4"),
            "ChatToolChoicePolicy must not special-case Gemma post-tool tool_choice."
        )
        #expect(
            !chatPolicy.contains("ToolChoiceOption.none"),
            "Post-tool finalization must not downgrade tool_choice to .none."
        )

        // Both agent loops reuse the resolved/requested tool_choice every
        // iteration (no post-tool downgrade), so the post-tool prompt extends the
        // calling prompt's KV prefix instead of re-prefilling.
        #expect(!agentRun.contains("finalizingPostToolChoice"))
        #expect(agentRun.contains("iterationReq.toolChoice = resolvedToolChoice"))
        #expect(agentRun.contains("iterationReq.tools = tools.isEmpty ? nil : tools"))
        #expect(!chatView.contains("finalizingPostToolChoice"))
        #expect(Self.chatToolChoiceComesFromPolicy(chatView))
        #expect(chatView.contains("toolChoice: requestedToolChoice"))
    }

    @Test("OpenAI chat completions endpoint does not inject agent context")
    func openAIChatCompletionsEndpointDoesNotInjectAgentContext() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        guard let start = handler.range(of: "private func handleChatCompletions("),
            let end = handler.range(
                of: "private func handleChatNDJSON(",
                range: start.lowerBound ..< handler.endIndex
            )
        else {
            Issue.record("Could not locate handleChatCompletions in HTTPHandler.swift")
            return
        }

        let chatCompletions = handler[start.lowerBound ..< end.lowerBound]
        #expect(chatCompletions.contains("let enrichedReq = req"))
        #expect(chatCompletions.contains("http_context_passthrough_done"))
        #expect(!chatCompletions.contains("enrichWithAgentContext("))
        #expect(!chatCompletions.contains("composeChatContext("))
        #expect(!chatCompletions.contains("injectMemoryPrefix("))
        #expect(!chatCompletions.contains("mergeAgentContextTools("))
    }

    @Test("HTTP agent context uses the native composed toolset without re-injection")
    func httpAgentContextUsesNativeComposedToolset() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let enrichment = try Self.functionBody(
            "private static func enrichWithAgentContext(",
            in: handler
        )

        #expect(enrichment.contains("SystemPromptComposer.composeChatContext("))
        #expect(enrichment.contains("mergeAgentContextTools(\n            composed.tools,"))
        #expect(!enrichment.contains("visibleDelegationToolNames("))
        #expect(!enrichment.contains("specs(forTools: Array(visibleDelegation))"))
    }

    @Test("Capability controls show readiness; the Orchestrator has no Image toggle")
    func capabilityControlsExposeReadiness() throws {
        let agents = try Self.source("Views/Agent/AgentsView.swift")
        let mainChat = try Self.source("Views/Settings/SubagentSettingsSection.swift")
        let browser = try Self.source("Views/Settings/BrowserSettingsView.swift")

        #expect(agents.contains("private func subagentReadiness("))
        #expect(agents.contains(#"\(callableSubagentCount) \(L("callable"))"#))
        #expect(agents.contains("readiness.statusMessage"))
        // Image is a custom-agent ability only: the Orchestrator's
        // Subagents section offers the allow-list and its readiness, never a
        // media switch.
        #expect(!mainChat.contains("imageDelegationEnabled"))
        #expect(!mainChat.contains("appleScriptDelegationEnabled"))
        #expect(mainChat.contains("mainSpawnReadiness"))
        #expect(browser.contains("CapabilityAgentToggles(\n                flag: .browserUse"))
    }

    @Test("Open Responses endpoint has v1 alias and does not inject agent context")
    func openResponsesEndpointHasV1AliasAndDoesNotInjectAgentContext() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let serverView = try Self.source("Views/Settings/ServerView.swift")

        #expect(handler.contains(#"path == "/responses" || path == "/v1/responses""#))
        #expect(serverView.contains(#"path: "/v1/responses""#))

        guard let start = handler.range(of: "private func handleOpenResponses("),
            let end = handler.range(
                of: "private func handleOpenResponsesStreaming(",
                range: start.lowerBound ..< handler.endIndex
            )
        else {
            Issue.record("Could not locate handleOpenResponses in HTTPHandler.swift")
            return
        }

        let responses = handler[start.lowerBound ..< end.lowerBound]
        #expect(responses.contains("toResponsesInferenceRequest()"))
        #expect(responses.contains("Self.applyOpenResponsesContext("))
        #expect(!responses.contains("toChatCompletionRequest()"))
        #expect(!responses.contains("enrichWithAgentContext("))
        #expect(!responses.contains("composeChatContext("))
        #expect(!responses.contains("injectMemoryPrefix("))
        #expect(!responses.contains("mergeAgentContextTools("))
    }

    @Test("server streaming endpoints honor runtime stream interval")
    func serverStreamingEndpointsHonorRuntimeStreamInterval() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let helper = try Self.source("Networking/HTTPLoopHelpers.swift")

        #expect(helper.contains("struct StreamDeltaCoalescer"))
        #expect(helper.contains("TokenEstimator.estimate(delta)"))

        let bridge = "ServerRuntimeSettingsStore.snapshot().generation.streamInterval"
        #expect(
            handler.components(separatedBy: bridge).count == 7,
            "Expected six streaming server paths to bridge generation.streamInterval through StreamDeltaCoalescer"
        )
        for signature in [
            "private func handleAgentRunEndpoint(", "private func handleChatCompletions(",
            "private func handleChatNDJSON(", "private func handleOllamaGenerate(",
            "private func handleAnthropicMessagesStreaming(", "private func handleOpenResponsesStreaming(",
        ] {
            let route = try Self.functionBody(signature, in: handler)
            #expect(route.contains(bridge), "\(signature) must honor the effective stream interval")
            #expect(route.contains("contentCoalescer.append("))
            #expect(route.contains("contentCoalescer.flush()"))
            #expect(route.contains("writerBound.value.writeContent(chunk") || route.contains("writerBound.value.writeTextDelta(chunk"))
        }
    }

    @Test("HTTP channel close cancels per-request streaming tasks")
    func httpChannelCloseCancelsPerRequestStreamingTasks() throws {
        let handler = try Self.source("Networking/HTTPHandler.swift")
        let helper = try Self.source("Networking/HTTPLoopHelpers.swift")
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")

        #expect(helper.contains("final class HTTPRequestTaskRegistry"))
        #expect(helper.contains("func cancelAll()"))
        #expect(helper.contains("task.cancel()"))
        #expect(handler.contains("private let requestTasks = HTTPRequestTaskRegistry()"))
        #expect(handler.contains("\"inference_activity\": inferenceActivities.map"))
        #expect(handler.contains("requestTasks.cancelAll()"))
        #expect(handler.contains("private func runRequestTask("))
        #expect(handler.contains("requestTasks.insert(id: id, task: task)"))
        #expect(handler.contains("defer { requestTasks.remove(id: id) }"))
        #expect(handler.contains("private final class ChannelCloseFutureBox: @unchecked Sendable"))
        #expect(handler.contains("private let channelCloseFuture = ChannelCloseFutureBox()"))
        #expect(handler.contains("channelCloseFuture.set(context.channel.closeFuture)"))
        #expect(handler.contains("channelCloseFuture.snapshot()?.whenComplete { _ in\n            task.cancel()"))
        #expect(handler.contains("func userInboundEventTriggered(context: ChannelHandlerContext, event: Any)"))
        #expect(handler.contains("if case ChannelEvent.inputClosed = event"))
        #expect(handler.contains("context.fireUserInboundEventTriggered(event)"))
        #expect(!handler.contains("intervalNanoseconds: 250_000_000"))
        #expect(handler.contains("let keepaliveTask = Self.startSSEKeepalive("))
        #expect(handler.contains("intervalNanoseconds: UInt64 = 15_000_000_000"))
        #expect(handler.contains("promise.futureResult.whenFailure"))
        #expect(handler.contains("ctx.value.close(promise: nil)"))
        #expect(handler.contains("ctx.value.read()"))
        #expect(handler.contains("let disconnected = SendableBool(false)"))
        #expect(handler.contains("disconnected: disconnected"))
        #expect(handler.contains("disconnected?.value = true"))
        #expect(handler.contains("if disconnected.value { throw CancellationError() }"))
        #expect(handler.contains("let channelClosed = SendableBool(false)"))
        #expect(handler.contains("let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)"))
        #expect(
            !handler.contains("ModelRuntime.shared.cancelGeneration(name:"),
            "A disconnected HTTP client must not cancel every concurrent request sharing its model"
        )
        #expect(
            handler.contains(
                "channelCloseFuture.snapshot()?.whenComplete { _ in\n            task.cancel()"
            ),
            "Disconnect cancellation must stay scoped to the exact route task"
        )
        #expect(
            handler.contains(
                "try Task.checkCancellation()\n                    let response = try await chatEngine.completeResponse(request: ResponsesInferenceRequest(chatCompletion: enrichedReq))"
            )
        )
        #expect(
            handler.contains(
                "let response = try await chatEngine.completeResponse(request: ResponsesInferenceRequest(chatCompletion: enrichedReq))\n                    try Task.checkCancellation()"
            )
        )
        #expect(handler.contains("var emittedSemanticDelta = false"))
        #expect(handler.contains("func markSemanticDeltaIfConnected()"))
        #expect(handler.contains("if self._isChannelActive.value && !disconnected.value && !channelClosed.value"))
        #expect(handler.contains("func markSemanticDeltaIfChannelActive()"))
        #expect(handler.contains("if self._isChannelActive.value {\n                    emittedSemanticDelta = true"))
        #expect(handler.contains("!wasResidentBeforeStream && !emittedSemanticDelta"))
        #expect(handler.contains("!self._isChannelActive.value || Task.isCancelled"))
        #expect(handler.contains("await ModelRuntime.shared.unload(name: model)"))
        let completionsStart = try #require(handler.range(of: "private func handleChatCompletions("))
        let completionsEnd = try #require(
            handler.range(
                of: "private func handleChatNDJSON(",
                range: completionsStart.upperBound ..< handler.endIndex
            )
        )
        let chatCompletions = String(handler[completionsStart.lowerBound ..< completionsEnd.lowerBound])
        #expect(chatCompletions.contains("func markSemanticDeltaIfConnected()"))
        #expect(chatCompletions.contains("markSemanticDeltaIfConnected()"))
        #expect(chatCompletions.contains("!disconnected.value && !channelClosed.value"))
        let ndjsonStart = try #require(handler.range(of: "private func handleChatNDJSON("))
        let ndjsonEnd = try #require(
            handler.range(
                of: "private func handleOllamaChatNonStreaming(",
                range: ndjsonStart.upperBound ..< handler.endIndex
            )
        )
        let ndjsonStreaming = String(handler[ndjsonStart.lowerBound ..< ndjsonEnd.lowerBound])
        #expect(
            ndjsonStreaming.contains(
                "let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: req.model)"
            )
        )
        #expect(ndjsonStreaming.contains("func markSemanticDeltaIfChannelActive()"))
        #expect(ndjsonStreaming.contains("await ModelRuntime.shared.unload(name: req.model)"))
        #expect(
            ndjsonStreaming.contains(
                "try Task.checkCancellation()\n                    if disconnected.value { throw CancellationError() }\n                    try accumulator.consume(event)"
            )
        )
        let anthropicStart = try #require(handler.range(of: "private func handleAnthropicMessagesStreaming("))
        let anthropicEnd = try #require(
            handler.range(
                of: "private func handleAnthropicMessagesNonStreaming(",
                range: anthropicStart.upperBound ..< handler.endIndex
            )
        )
        let anthropicStreaming = String(handler[anthropicStart.lowerBound ..< anthropicEnd.lowerBound])
        #expect(
            anthropicStreaming.contains(
                "let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)"
            )
        )
        #expect(anthropicStreaming.contains("func markSemanticDeltaIfChannelActive()"))
        #expect(anthropicStreaming.contains("markSemanticDeltaIfChannelActive()"))
        #expect(anthropicStreaming.contains("await ModelRuntime.shared.unload(name: model)"))
        #expect(
            anthropicStreaming.contains(
                "try Task.checkCancellation()\n                    if disconnected.value { throw CancellationError() }\n                    try accumulator.consume(event)"
            )
        )
        let responsesStart = try #require(handler.range(of: "private func handleOpenResponsesStreaming("))
        let responsesEnd = try #require(
            handler.range(
                of: "private func handleOpenResponsesNonStreaming(",
                range: responsesStart.upperBound ..< handler.endIndex
            )
        )
        let responsesStreaming = String(handler[responsesStart.lowerBound ..< responsesEnd.lowerBound])
        #expect(
            responsesStreaming.contains(
                "let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)"
            )
        )
        #expect(responsesStreaming.contains("var emittedSemanticDelta = false"))
        #expect(responsesStreaming.contains("emittedSemanticDelta = self._isChannelActive.value"))
        #expect(responsesStreaming.contains("!wasResidentBeforeStream && !emittedSemanticDelta"))
        #expect(responsesStreaming.contains("await ModelRuntime.shared.unload(name: model)"))
        #expect(
            responsesStreaming.contains(
                "try Task.checkCancellation()\n                    if disconnected.value { throw CancellationError() }\n                    try accumulator.consume(event)"
            )
        )
        let errorStart = try #require(handler.range(of: "func errorCaught"))
        let errorEnd = try #require(
            handler.range(of: "    // MARK: - CORS", range: errorStart.upperBound ..< handler.endIndex)
        )
        let errorCaught = String(handler[errorStart.lowerBound ..< errorEnd.lowerBound])
        #expect(errorCaught.contains("requestTasks.cancelAll()"))
        #expect(runtime.contains("func cancelGeneration(name: String) async"))
        #expect(runtime.contains("await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)"))
        #expect(
            chatEngine.contains("for try await delta in stream {\n                        try Task.checkCancellation()")
        )
        #expect(chatEngine.contains("for try await delta in stream {\n                try Task.checkCancellation()"))

        #expect(
            !handler.contains("\n        Task(priority: .userInitiated)"),
            "Per-request HTTP work must go through runRequestTask so channelInactive can cancel model loads/generation"
        )
        #expect(handler.components(separatedBy: "runRequestTask(priority: .userInitiated)").count >= 8)
        for signature in [
            "private func handleChatCompletions(", "private func handleChatNDJSON(",
            "private func handleOllamaGenerate(", "private func handleAnthropicMessagesStreaming(",
            "private func handleOpenResponsesStreaming(",
        ] {
            let route = try Self.functionBody(signature, in: handler)
            let dispatch = try #require(route.range(of: ".streamResponses(request:"))
            let cancellation = try #require(route.range(of: "try Task.checkCancellation()"))
            #expect(cancellation.lowerBound < dispatch.lowerBound, "\(signature) must cancel before load/dispatch")
            let normalizedRoute = route.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
            #expect(normalizedRoute.contains("try Task.checkCancellation()\nif disconnected.value { throw CancellationError() }\ntry accumulator.consume(event)"),
                "\(signature) must cancel before consuming each typed event")
            #expect(!route.contains(".streamChat(request:"))
        }
        let collector = try Self.source("Services/Inference/ResponsesGenerationResult.swift")
        #expect(collector.contains("for try await event in stream {\n            try Task.checkCancellation()"))
        let nativeStream = try Self.source("Services/Inference/ResponsesGenerationEvent.swift")
        #expect(nativeStream.contains("continuation.onTermination"))
        #expect(nativeStream.contains("producer.cancel()"))
    }

    /// Lock the removal of the `activeGenerationTask?.value` gate at
    /// the entry of `generateEventStream`. The gate was serializing
    /// every same-model overlapping request before vmlx's `BatchEngine`
    /// could see it, defeating continuous batching. The field's own
    /// doc (lines 82-87) says "lease drives correctness — many can be
    /// active simultaneously"; if a future refactor reintroduces the
    /// gate, this test breaks first and forces the discussion.
    @Test("ModelRuntime.generateEventStream does not serialize on activeGenerationTask")
    func generateEventStreamDoesNotSerializeOnActiveGenerationTask() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        // The gate would look like `_ = await activeGenerationTask?.value`
        // anywhere outside `cancelActiveGeneration()` (which legitimately
        // awaits the task on shutdown). The pattern here is narrow: any
        // `await activeGenerationTask?.value` on a line whose enclosing
        // function is NOT `cancelActiveGeneration` is the gate we removed.
        // We assert the public-side gate is gone by spot-checking the
        // generation entry point's neighborhood and the explanatory
        // comment that locks the rationale.
        #expect(
            runtime.contains("// No serialization gate against `activeGenerationTask` here:"),
            "ModelRuntime.generateEventStream must keep the explanatory comment that documents why the gate was removed; if the comment goes away, the policy is undocumented and the next refactor may silently reintroduce serialization"
        )
        #expect(
            runtime.contains("ModelLease` is the authoritative"),
            "Comment must call out that the lease is the authoritative concurrency signal"
        )
        // The cancelActiveGeneration helper still legitimately awaits
        // the task; that's fine and remains in the file.
        #expect(
            runtime.contains("private func cancelActiveGeneration(for modelName: String? = nil) async {"),
            "cancelActiveGeneration() must still exist for shutdown / clearAll cancellation paths"
        )
        #expect(
            runtime.contains("modelName == nil || record.modelName == modelName"),
            "cancelActiveGeneration(for:) must scope cancellation to the requested model (nil = cancel all)"
        )
        #expect(
            runtime.contains("await cancelActiveGeneration(for: name)"),
            "ModelRuntime.unload(name:) must scope defensive cancellation to the model being unloaded"
        )
    }

    @Test("explicit model unload drains its generation wrapper before waiting for the lease")
    func explicitModelUnloadDrainsGenerationBeforeLease() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let start = try #require(runtime.range(of: "private func unloadClaimed("))
        let end = try #require(
            runtime.range(
                of: "private func finishResidencyUnloadClaim(",
                range: start.upperBound ..< runtime.endIndex
            )
        )
        let unloadBody = String(runtime[start.lowerBound ..< end.lowerBound])

        let shutdown = try #require(
            unloadBody.range(of: "await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)")
        )
        let cancel = try #require(
            unloadBody.range(
                of: "await cancelActiveGeneration(for: name)",
                range: shutdown.upperBound ..< unloadBody.endIndex
            )
        )
        let leaseWait = try #require(
            unloadBody.range(
                of: "await ModelLease.shared.waitForZero(",
                range: cancel.upperBound ..< unloadBody.endIndex
            )
        )

        #expect(shutdown.lowerBound < cancel.lowerBound)
        #expect(cancel.lowerBound < leaseWait.lowerBound)
        #expect(
            unloadBody.components(separatedBy: "await cancelActiveGeneration(for: name)").count == 2,
            "Explicit unload must cancel the selected model exactly once"
        )
    }

    @Test("model cache unload UI exposes progress and fail-closed result")
    func modelCacheUnloadUIExposesProgressAndFailure() throws {
        let service = try Self.source("Services/Inference/MLXService.swift")
        let windows = try Self.source("Managers/Chat/ChatWindowManager.swift")
        let chat = try Self.source("Views/Chat/ChatView.swift")
        let warmup = try Self.source("Services/Chat/ChatWarmupController.swift")
        let view = try Self.source("Views/Model/ModelCacheInspectorView.swift")

        #expect(service.contains("leaseDrainTimeoutSeconds: Double = 5"))
        #expect(service.contains(") async -> Bool"))
        #expect(service.contains("leaseDrainTimeoutSeconds: leaseDrainTimeoutSeconds"))
        #expect(
            service.contains(
                "ChatWindowManager.shared.prepareSessionsForExplicitModelUnload(named: name)"
            )
        )
        #expect(windows.contains("func prepareSessionsForExplicitModelUnload(named name: String)"))
        #expect(windows.contains("session.prepareForExplicitModelUnload()"))
        #expect(chat.contains("func prepareForExplicitModelUnload()"))
        #expect(chat.contains("if isSendActiveForComposer"))
        #expect(chat.contains("stop()"))
        #expect(warmup.contains("func cancelPendingWorkForExplicitModelUnload()"))
        #expect(view.contains("isUnloading: unloadingNames.contains(item.name)"))
        #expect(view.contains("Text(isUnloading ? \"Unloading…\" : \"Unload\", bundle: .module)"))
        #expect(view.contains(".disabled(isUnloading)"))
        #expect(view.contains("guard didUnload else"))
        #expect(view.contains("model-cache-unload-failure"))
        #expect(view.contains(".modelRuntimeResidencyChanged"))
    }

    /// Lock the cold-load drain discipline. Swift task cancellation is
    /// cooperative; a cancelled `loadModelContainer` can still be inside MLX
    /// weight materialization. Starting a replacement load before the old task
    /// drains leaves two independent MLX load/eval paths racing on Metal.
    @Test("ModelRuntime drains superseded cold loads before starting replacements")
    func modelRuntimeDrainsSupersededColdLoads() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(runtime.contains("private struct LoadingTaskRecord"))
        #expect(runtime.contains("supersededLoadingTaskIDs"))
        #expect(runtime.contains("private func cancelAndDrainLoadingTasks"))
        #expect(runtime.contains("record.task.cancel()"))
        #expect(runtime.contains("try? await record.task.value"))
        #expect(runtime.contains("holder.container.disableCaching()"))
        #expect(runtime.contains("loadContainer: strict drain of in-flight load"))
        // Publication can await cache configuration. Each caller must validate
        // its own parent-retention permit again after that suspension point.
        #expect(runtime.components(separatedBy: "let published = try await finishLoadedContainer").count == 4)
        let normalizedRuntime = runtime.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        let postPublicationReturn = "try validateParentRetention(parentRetention, target: name)\nreturn published"
        #expect(normalizedRuntime.components(separatedBy: postPublicationReturn).count == 4)
        #expect(
            !runtime.contains("loadingTasks[other]?.cancel()"),
            "Strict single-model replacement must not fire-and-forget cancel an in-flight model load"
        )
    }

    @Test("app termination stops sessions before draining model runtime")
    func appTerminationStopsSessionsBeforeDrainingModelRuntime() throws {
        let appDelegate = try Self.source("AppDelegate.swift")
        let start = try #require(appDelegate.range(of: "public func applicationShouldTerminate"))
        let end = try #require(
            appDelegate.range(
                of: "public func applicationWillTerminate",
                range: start.upperBound ..< appDelegate.endIndex
            )
        )
        let body = String(appDelegate[start.lowerBound ..< end.lowerBound])

        let stopSessions = try #require(body.range(of: "ChatWindowManager.shared.stopAllSessions()"))
        let clearRuntime = try #require(body.range(of: "await ModelRuntime.shared.clearAll(quit: true)"))
        let replyTerminate = try #require(
            body.range(of: "NSApp.reply(toApplicationShouldTerminate: true)")
        )

        #expect(stopSessions.lowerBound < clearRuntime.lowerBound)
        #expect(clearRuntime.lowerBound < replyTerminate.lowerBound)
        #expect(body.contains("return .terminateLater"))

        // Hang audit: the teardown must be bounded (every step wrapped in a
        // deadline) and must always reply via a watchdog-guarded one-shot so
        // a stuck step can never strand the app in "quitting".
        #expect(
            body.contains("runWithDeadline"),
            "applicationShouldTerminate steps must be bounded by runWithDeadline so a stuck await can't hang quit"
        )
        #expect(
            body.contains("replyToTerminationOnce()"),
            "termination reply must funnel through the watchdog-guarded one-shot"
        )
        #expect(
            body.contains("Quit watchdog fired"),
            "a global quit watchdog must force the termination reply if the teardown chain wedges"
        )

        // Reentrancy guard: a second/racing quit must early-return without
        // spawning a duplicate teardown chain + watchdog.
        #expect(
            body.contains("if isTerminating"),
            "applicationShouldTerminate must guard against re-entry with isTerminating"
        )
        #expect(
            body.contains("isTerminating = true"),
            "applicationShouldTerminate must latch isTerminating on first entry"
        )
        // The only `hasRepliedToTermination = false` allowed is the stored
        // property's default initializer; resetting it on entry would defeat
        // the reentrancy guard, so there must be exactly one occurrence.
        #expect(
            body.components(separatedBy: "hasRepliedToTermination = false").count - 1 == 1,
            "the reply flag must not be reset on entry — that would defeat the reentrancy guard"
        )

        // Reordering: the must-not-orphan steps (cancel generations, child
        // process / NIO / VM teardown) must run BEFORE the abandonable
        // MLX/memory tail, so a watchdog firing only ever cuts GPU/memory.
        let cancelGen = try #require(body.range(of: "await ModelRuntime.shared.cancelAllGenerations()"))
        let liveExec = try #require(body.range(of: "await LiveExecRegistry.shared.terminateAll()"))
        let ensureShutdown = try #require(body.range(of: "await self.serverController.ensureShutdown()"))
        let flush = try #require(body.range(of: "await MemoryService.shared.flushAllPending"))

        #expect(
            cancelGen.lowerBound < ensureShutdown.lowerBound,
            "generations must be cancelled (ending SSE) before NIO shutdown so the server can drain"
        )
        #expect(
            liveExec.lowerBound < flush.lowerBound,
            "orphan-prone child processes must be killed before the abandonable memory/MLX tail"
        )
        #expect(
            ensureShutdown.lowerBound < clearRuntime.lowerBound,
            "network/VM teardown must run before the abandonable MLX clearAll tail"
        )

        let runtime = try Self.source("Services/ModelRuntime.swift")
        let clearAllBody = try Self.functionBody("func clearAll(quit:", in: runtime)
        let clearCancel = try #require(
            clearAllBody.range(of: "await cancelAllGenerations()")
        )
        let awaitIdleTeardown = try #require(
            clearAllBody.range(of: "let idleTeardownTasks = idleResidencyTeardowns.values.map")
        )
        #expect(
            clearCancel.lowerBound < awaitIdleTeardown.lowerBound,
            "clearAll must cancel generations before awaiting pre-commit idle teardown tasks"
        )
    }

    @Test("NIO server stop reports completion so the group isn't dropped mid-shutdown")
    func nioServerStopReportsCompletion() throws {
        let server = try Self.source("Networking/OsaurusServer.swift")
        // `stop` must return whether the EventLoopGroup actually shut down.
        #expect(
            server.contains("func stop(gracefully: Bool = true) async -> Bool"),
            "OsaurusServer.stop must return whether shutdown completed"
        )

        let controller = try Self.source("Networking/ServerController.swift")
        let start = try #require(controller.range(of: "func ensureShutdown() async"))
        let end = try #require(
            controller.range(of: "init()", range: start.upperBound ..< controller.endIndex)
        )
        let body = String(controller[start.lowerBound ..< end.lowerBound])

        // Quit-path drain must be bounded (`gracefully: false`) so a
        // lingering SSE child channel can't stall quit. Server lifecycles
        // now run on the process-wide shared EventLoopGroup which is never
        // shut down, so there is no mid-shutdown group to keep rooted (the
        // issue #860 "stay rooted on timeout" contract no longer applies)
        // and the actor is always released.
        #expect(
            body.contains("await server.stop(gracefully: false)"),
            "ensureShutdown must run a bounded (non-graceful) NIO drain on the quit path"
        )
        #expect(
            body.contains("serverActor = nil"),
            "ensureShutdown must release the server actor after the bounded drain"
        )
    }

    @Test("startup completion is tied to server bind, not plugin loading")
    func startupCompletionIsTiedToServerBindNotPluginLoading() throws {
        let appDelegate = try Self.source("AppDelegate.swift")
        let launchBody = try Self.functionBody(
            "public func applicationDidFinishLaunching(_ notification: Notification)",
            in: appDelegate
        )
        let observerBody = try Self.functionBody("private func setupObservers()", in: appDelegate)
        let successfulStartBody = try Self.functionBody(
            "private func completeFirstSuccessfulServerStart()",
            in: appDelegate
        )

        let startupCompleteCall = "LaunchGuard.markStartupComplete()"
        let startupCompleteCount = appDelegate.components(separatedBy: startupCompleteCall).count - 1
        #expect(
            startupCompleteCount == 3,
            "startup completion should only be cleared by the test-host branch, handled startup-error branch, and first-successful-server-start hook"
        )

        let serverBind = try #require(launchBody.range(of: "await serverStartupTask.value"))
        let keychainBranch = try #require(launchBody.range(of: "if keychainDisabledTestMode {"))
        let safeModeBranch = try #require(
            launchBody.range(
                of: "} else if !shouldLoadPluginsAtStartup {",
                range: keychainBranch.upperBound ..< launchBody.endIndex
            )
        )
        let keychainStartupComplete = try #require(
            launchBody.range(of: startupCompleteCall, range: keychainBranch.upperBound ..< safeModeBranch.lowerBound)
        )
        let runningCheck = try #require(launchBody.range(of: "if serverController.isRunning {"))
        let completionHook = try #require(launchBody.range(of: "completeFirstSuccessfulServerStart()"))
        let handledStartupErrorComplete = try #require(
            launchBody.range(
                of: "LaunchGuard.markStartupComplete()",
                range: completionHook.upperBound ..< launchBody.endIndex
            )
        )
        let isRunningSink = try #require(observerBody.range(of: "serverController.$isRunning"))
        let runningObserverHook = try #require(
            observerBody.range(of: "if isRunning {\n                    self?.completeFirstSuccessfulServerStart()")
        )
        let configurationSink = try #require(observerBody.range(of: "serverController.$configuration"))
        let successfulBindGuard = try #require(
            successfulStartBody.range(of: "guard serverController.isRunning else { return }")
        )
        let firstSuccessGuard = try #require(
            successfulStartBody.range(of: "guard !hasCompletedFirstServerStartWork else { return }")
        )
        let startupComplete = try #require(successfulStartBody.range(of: startupCompleteCall))
        let pluginLoad = try #require(
            successfulStartBody.range(of: "await PluginManager.shared.ensurePromptCatalogReady()")
        )
        let pluginRepositoryRefresh = try #require(
            successfulStartBody.range(of: "PluginRepositoryService.shared.startBackgroundRefresh()")
        )

        #expect(
            keychainBranch.lowerBound < keychainStartupComplete.lowerBound
                && keychainStartupComplete.lowerBound < safeModeBranch.lowerBound,
            "keychain-disabled test hosts must clear LaunchGuard without requiring a successful local bind"
        )
        #expect(
            serverBind.lowerBound < runningCheck.lowerBound && runningCheck.lowerBound < completionHook.lowerBound,
            "the initial server startup task must feed the first-successful-server-start hook only after checking bind success"
        )
        #expect(
            completionHook.lowerBound < handledStartupErrorComplete.lowerBound,
            "handled startup errors must clear LaunchGuard without running plugin or repository startup work"
        )
        #expect(
            isRunningSink.lowerBound < runningObserverHook.lowerBound
                && runningObserverHook.lowerBound < configurationSink.lowerBound,
            "later successful starts must also feed the first-successful-server-start hook"
        )
        #expect(
            successfulBindGuard.lowerBound < startupComplete.lowerBound,
            "LaunchGuard must mark startup complete only after successful server startup"
        )
        #expect(
            firstSuccessGuard.lowerBound < startupComplete.lowerBound,
            "first-successful-server-start work must be idempotent across initial and later start notifications"
        )
        #expect(
            startupComplete.lowerBound < pluginLoad.lowerBound,
            "plugin loading must start after startup completion"
        )
        #expect(
            startupComplete.lowerBound < pluginRepositoryRefresh.lowerBound,
            "plugin repository refresh must start after startup completion"
        )
    }

    @Test("safe-mode recovery restores all launch-skipped subsystems")
    func safeModeRecoveryRestoresSkippedSubsystems() throws {
        let appDelegate = try Self.source("AppDelegate.swift")
        let observerBody = try Self.functionBody("private func setupSafeModeRecovery()", in: appDelegate)
        let recoveryBody = try Self.functionBody(
            "private func recoverFromSafeMode(recoveredFeatures: LaunchGuard.Feature)",
            in: appDelegate
        )

        #expect(observerBody.contains("LaunchGuard.Feature(rawValue: rawFeatures)"))
        #expect(
            recoveryBody.contains("guard !recoveredFeatures.isEmpty else { return }"),
            "safe-mode recovery must not burn its one-shot guard on a missing or empty recoveredFeatures payload"
        )
        #expect(
            recoveryBody.contains(
                "if recoveredFeatures.contains(.plugins)"
            ) && recoveryBody.contains("await PluginManager.shared.loadAll()")
        )
        #expect(
            recoveryBody.contains(
                "if recoveredFeatures.contains(.plugins)"
            ) && recoveryBody.contains("PluginRepositoryService.shared.startBackgroundRefresh()")
        )
        #expect(
            recoveryBody.contains(
                "if recoveredFeatures.contains(.sandbox)"
            ) && recoveryBody.contains("SandboxToolRegistrar.shared.start()")
        )
        #expect(
            recoveryBody.contains(
                "if recoveredFeatures.contains(.distillation)"
            ) && recoveryBody.contains("await MemoryConsolidator.shared.start()")
                && recoveryBody.contains("await self?.launchEmbeddingInitTask?.value")
        )
        #expect(
            recoveryBody.contains(
                "if recoveredFeatures.contains(.autoModelLoad)"
            ) && recoveryBody.contains("await SpeechService.shared.autoLoadIfNeeded()")
        )
    }

    @Test("live proof keychain-disabled mode keeps app startup off user Keychain")
    func liveProofKeychainDisabledModeKeepsStartupOffUserKeychain() throws {
        let paths = try Self.source("Utils/OsaurusPaths.swift")
        let storage = try Self.source("Identity/StorageKeyManager.swift")
        let appDelegate = try Self.source("AppDelegate.swift")
        let keychainHelper = try Self.source("Services/Keychain/KeychainQueryHelpers.swift")
        let agentSecrets = try Self.source("Services/Keychain/AgentSecretsKeychain.swift")
        let toolSecrets = try Self.source("Services/Keychain/ToolSecretsKeychain.swift")
        let remoteProvider = try Self.source("Services/Provider/RemoteProviderKeychain.swift")
        let mcpProvider = try Self.source("Services/MCP/MCPProviderKeychain.swift")

        #expect(paths.contains("OSAURUS_TEST_ROOT"))
        #expect(storage.contains("OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS"))
        #expect(storage.contains("generateInMemoryKey()"))
        #expect(storage.contains("if Self.disablesKeychainForProcess"))
        #expect(appDelegate.contains("private var keychainDisabledTestMode"))
        #expect(appDelegate.contains("private var keychainDisabledUIPresentationMode"))
        #expect(appDelegate.contains("OSAURUS_KEYCHAIN_FREE_SHOW_UI"))
        #expect(appDelegate.contains("Keychain disabled by OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1"))
        #expect(appDelegate.contains("if keychainDisabledTestMode {"))
        // The provider connects stay behind the keychain-disabled gate and
        // run concurrently (one slow MCP server must not delay every model
        // provider).
        let mcpConnect = try #require(
            appDelegate.range(
                of: "async let mcpConnects: Void = MCPProviderManager.shared.connectEnabledProviders()"
            )
        )
        let remoteConnect = try #require(
            appDelegate.range(
                of:
                    "async let remoteConnects: Void =\n                    RemoteProviderManager.shared.connectEnabledProviders()"
            )
        )
        let connectGate = try #require(
            appDelegate.range(
                of:
                    "if !keychainDisabledTestMode {\n                // MCP and remote-provider startup connects run concurrently:"
            )
        )
        #expect(connectGate.lowerBound < mcpConnect.lowerBound)
        #expect(mcpConnect.lowerBound < remoteConnect.lowerBound)
        // Keychain-free launches skip the sandbox unless a live sandbox proof
        // opts in explicitly.
        #expect(
            appDelegate.contains(
                "if (!keychainDisabledTestMode || keychainDisabledSandboxMode) && !LaunchGuard.shouldSkip(.sandbox) {\n            SandboxToolRegistrar.shared.start()"
            )
        )
        #expect(appDelegate.contains(#"environment["OSAURUS_KEYCHAIN_FREE_SANDBOX"] == "1""#))
        #expect(appDelegate.contains("Headless live-proof launches only need the local HTTP server"))
        #expect(appDelegate.contains("keychainDisabledTestMode && !keychainDisabledUIPresentationMode"))
        #expect(keychainHelper.contains("disablesKeychainForProcess"))
        #expect(agentSecrets.contains("if KeychainQueryHelpers.disablesKeychainForProcess { return nil }"))
        #expect(toolSecrets.contains("if KeychainQueryHelpers.disablesKeychainForProcess { return nil }"))
        #expect(remoteProvider.contains("if KeychainQueryHelpers.disablesKeychain(for: service) { return nil }"))
        #expect(mcpProvider.contains("if KeychainQueryHelpers.disablesKeychainForProcess { return nil }"))
    }

    @Test("ModelRuntime uses typed vmlx load configuration")
    func modelRuntimeUsesTypedVMLXLoadConfiguration() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(runtime.contains("var loadConfiguration = mtpPlan.loadConfiguration"))
        let normalizedRuntime = runtime.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        #expect(
            normalizedRuntime.contains(
                "loadConfiguration.alignmentRepairAuthorization = alignmentRepairActivity == nil ? .disabled : .directUserSend"
            ),
            "Alignment repair authorization must remain tied to a direct user send, independently of formatting."
        )
        #expect(runtime.contains("loadConfiguration: loadConfiguration"))
        #expect(runtime.contains("resolvedLoadConfiguration("))
        #expect(runtime.contains("resolveMemorySafetyLoadPlan("))
        #expect(runtime.contains("ServerRuntimeSettingsStore.resolvedMemorySafetyPlan("))
        #expect(runtime.contains("baseLoadConfiguration: loadConfiguration"))
        #expect(runtime.contains("request: request"))
        #expect(runtime.contains("VMLXMemoryRequestEstimate("))
        #expect(runtime.contains("estimatedMemorySafetyWorkingSetBytes("))
        #expect(runtime.contains("lastMemorySafetyLoadDecision = MemorySafetyLoadDecision("))
        #expect(runtime.contains("if !blockingIssueMessages.isEmpty"))
        #expect(runtime.contains("memorySafetySummary: memorySafetyPlan.displaySummary"))
        #expect(runtime.contains("base: .osaurusProduction"))
        #expect(runtime.contains("baseLoadConfiguration: .osaurusProduction"))
        #expect(runtime.contains("loadConfiguration: memorySafetyPlan.loadConfiguration"))
        #expect(!runtime.contains("base: .default"))
        #expect(!runtime.contains("loadConfiguration: .default"))
        #expect(!runtime.contains("throw LoadRefusedError("))
        #expect(
            !runtime.contains(
                "loadModelContainer(\n                from: localURL,\n                using: tokenizerLoader\n            )"
            ),
            "ModelRuntime must not use the plain local-directory load overload; it bypasses vmlx LoadConfiguration.osaurusProduction, including load-time memory caps, mmap safetensors, and canonical model residency"
        )
    }

    @Test("ModelRuntime keeps weight-size directory scans out of the default load path")
    func modelRuntimeWeightSizePreflightIsManualMultiModelOnly() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let start = try #require(runtime.range(of: "private static func computeWeightsSizeBytes"))
        let end =
            runtime.range(of: "private static func findLocalDirectory", range: start.upperBound ..< runtime.endIndex)?
            .lowerBound
            ?? runtime.endIndex
        let body = String(runtime[start.lowerBound ..< end])

        #expect(body.contains("contentsOfDirectory("))
        let knownMiMoN2Size = try #require(body.range(of: "knownMiMoOrN2JANGTQWeightsSizeBytes"))
        let indexRead = try #require(body.range(of: "Data(contentsOf: indexURL)"))
        #expect(
            knownMiMoN2Size.lowerBound < indexRead.lowerBound,
            "Known MiMo/N2 JANGTQ app preflight must not open external index JSON before it can use exact bundle-size metadata."
        )
        let totalSize = try #require(body.range(of: "metadata[\"total_size\"]"))
        let shardLoop = try #require(body.range(of: "for shardCount in 2 ... 256"))
        #expect(
            totalSize.lowerBound < shardLoop.lowerBound,
            "Sharded safetensors bundles must use metadata.total_size before probing every shard file on external volumes."
        )
        #expect(
            !body.contains("enumerator("),
            "Weight-size preflight must not recursively walk huge model bundles or symlinked cache folders on the request path."
        )
        #expect(
            body.contains("model-%05d-of-%05d.safetensors")
                && body.contains("fileURL.pathExtension.lowercased() == \"safetensors\""),
            "Weight-size preflight must count known numbered shards and fall back to a shallow safetensors sum so unknown layouts cannot report 0 bytes."
        )

        // Anchor on the name only — the parameter list grows (it gained
        // `intent:` for residency safety) and pinning the full signature makes
        // this preflight-ordering test fail for reasons that have nothing to do
        // with preflight ordering.
        let loadStart = try #require(runtime.range(of: "func loadContainer("))
        let loadEnd = try #require(
            runtime.range(of: "let loadID = allocateLoadingTaskID()", range: loadStart.upperBound ..< runtime.endIndex)
        )
        let loadPreflight = String(runtime[loadStart.lowerBound ..< loadEnd.lowerBound])
        // `computeWeightsSizeBytes` is a shallow (non-recursive) directory
        // listing — the `enumerator(` guard above keeps it off the deep-walk
        // path. It is now computed for EVERY policy (not just manualMultiModel)
        // because the pre-load RAM-feasibility gate and the in-flight-load
        // reservation both need the incoming bundle's footprint up front.
        #expect(loadPreflight.contains("if policy == .manualMultiModel"))
        #expect(
            loadPreflight.contains("let weightsBytes = Self.computeWeightsSizeBytes(at: localURL, modelName: name)")
        )
        #expect(
            loadPreflight.contains("let loadFootprintBytes = Self.effectiveLoadFootprintBytes("),
            "Every production load must use the shared compute-weight estimate; mmap must not imply a disabled compression discount."
        )
        #expect(
            loadPreflight.contains(
                "let preliminaryMemorySafetyPlan = Self.resolveMemorySafetyLoadPlan("
            )
                && loadPreflight.contains(
                    "!preliminaryMemorySafetyPlan.loadConfiguration.useMmapSafetensors"
                )
                && loadPreflight.contains(
                    "refuseOnShortfall: willMaterialize && !automaticMemoryLimitsDisabled"
                )
                && loadPreflight.contains(
                    "ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled("
                ),
            "Materialization and load refusal must follow the same resolved Memory Safety plan and explicit No Automatic Limits setting as the settings UI."
        )
        #expect(
            loadPreflight.contains("request: VMLXMemoryRequestEstimate(")
                && loadPreflight.contains("workingSetBytes: estimatedWorkingSetBytes")
                && loadPreflight.contains("throw NSError("),
            "Strict/custom-budget blocking issues must be enforced from the real pre-load working-set estimate before vMLX begins loading."
        )
        // Feasibility gate + concurrent-load reservation must run before the
        // load task is allocated, so a cold load can't bypass RAM accounting.
        #expect(
            loadPreflight.contains("inflightLoadWeights[name] = loadFootprintBytes"),
            "Cold loads must reserve their footprint before the feasibility gate so a parallel load of another model can't double-book unified memory."
        )
        #expect(
            runtime.contains("private var coldLoadActive = false")
                && runtime.contains("private func acquireColdLoadSlot() async")
                && runtime.contains("private func releaseColdLoadSlot()")
                && loadPreflight.contains("await acquireColdLoadSlot()")
                && loadPreflight.contains("defer { releaseColdLoadSlot() }"),
            "Cold loads must serialize before vmlx model materialization; RAM accounting alone does not prevent concurrent MLX/Metal command-buffer setup."
        )
        #expect(
            loadPreflight.contains("checkRAMFeasibility("),
            "All policies must record the pre-load RAM feasibility assessment before vmlx starts loading."
        )
        #expect(
            runtime.contains("ServerRuntimeSettingsStore.modelLoadRAMThresholds(")
                && !runtime.contains("ramHardThreshold = 0.90")
                && !runtime.contains("ramSoftThreshold = 0.70")
                && !runtime.contains("* 0.70"),
            "RAM load thresholds must come from persisted server configuration, not hidden hardcoded ModelRuntime constants."
        )
        #expect(
            runtime.contains("availableMemoryBytes()")
                && runtime.contains("requiredAvailable > available")
                && runtime.contains("incomingLoadFootprintBytes")
                && runtime.contains("availableMemoryBytes: available"),
            "The load assessment must track available memory and expose it through health/logs without using it as a hard RAM block."
        )
        // The verdict math lives in the shared builder so the advisory
        // pre-load gate and the chat input's candidate projection can't
        // drift apart.
        let assessmentBody = try Self.functionBody(
            "static func buildRAMFeasibility",
            in: runtime
        )
        // RAM pressure must not refuse a user-requested load: unified memory
        // makes both free pages and projected hard-threshold estimates
        // advisory for mmap-backed JANG/JANGTQ/quantized loads.
        #expect(
            assessmentBody.contains("let lowAvailable = available > 0 && requiredAvailable > available")
                && assessmentBody.contains("projected > hardLimit || projected > softLimit || lowAvailable")
                && !assessmentBody.contains("throw LoadRefusedError(")
                && !assessmentBody.contains("verdict = .refused"),
            "RAM pressure must warn as .tight, not throw or mark a hard refusal before vMLX attempts the load."
        )
        let advisoryGateBody = try Self.functionBody(
            "private func checkRAMFeasibility",
            in: runtime
        )
        #expect(
            advisoryGateBody.contains("buildRAMFeasibility(")
                && !advisoryGateBody.contains("throw LoadRefusedError("),
            "The pre-load gate must route through the shared assessment builder and stay advisory."
        )

        let health = try Self.source("Networking/HTTPHandler.swift")
        #expect(health.contains("\"available_memory_bytes\": f.availableMemoryBytes"))
        #expect(health.contains("\"required_available_bytes\": f.requiredAvailableBytes"))
        #expect(health.contains("\"incoming_load_footprint_bytes\": f.incomingLoadFootprintBytes"))
        #expect(
            health.contains("\"automatic_memory_limits_disabled\":")
                && health.contains("f.automaticMemoryLimitsDisabled")
        )
    }

    @Test("coalesced model load installs cache policy before publishing its holder")
    func modelLoadInstallsCacheCoordinatorBeforePublication() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let taskStart = try #require(
            runtime.range(of: "let task = Task<SessionHolder, Error>")
        )
        let taskEnd = try #require(
            runtime.range(
                of: "loadingTasks[name] = LoadingTaskRecord",
                range: taskStart.upperBound ..< runtime.endIndex
            )
        )
        let taskBody = String(runtime[taskStart.lowerBound ..< taskEnd.lowerBound])
        let install = try #require(
            taskBody.range(of: "await Self.installCacheCoordinator(on: holder, keepCacheInRAM: keepCacheInRAM)")
        )
        let returnHolder = try #require(
            taskBody.range(of: "return holder", range: install.upperBound ..< taskBody.endIndex)
        )

        #expect(install.lowerBound < returnHolder.lowerBound)
        #expect(
            runtime.contains(
                "private nonisolated static func installCacheCoordinator("
            )
        )

        let finishStart = try #require(
            runtime.range(of: "private func finishLoadedContainer(")
        )
        let finishEnd = try #require(
            runtime.range(
                of: "/// Unload `name`",
                range: finishStart.upperBound ..< runtime.endIndex
            )
        )
        let finishBody = String(runtime[finishStart.lowerBound ..< finishEnd.lowerBound])
        #expect(
            !finishBody.contains("installCacheCoordinator"),
            "Actor-reentrant post-load finalization must not publish a holder before its cache coordinator is attached."
        )
    }

    @Test("Vision metadata uses bundle evidence while text runtime policies stay separate")
    func mimoAndN2TextRuntimeMetadataAvoidsVLMBundleReads() throws {
        let model = try Self.source("Models/Configuration/MLXModel.swift")
        let vlm = try Self.source("Models/Configuration/VLMDetection.swift")
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(model.contains("VLMDetection.isVLM(at: localDirectory)"))
        #expect(!vlm.contains("ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily"))
        #expect(vlm.contains("LocalVisionEvidence.inspect(directory).hasVision"))
        #expect(vlm.contains("ExternalModelLocator.path(forId: id)"))

        #expect(!runtime.contains("private static func isRoutedJANGTQCompressionLoad"))
        #expect(!runtime.contains("let hotFraction = 0.30"))

        let mtpStart = try #require(runtime.range(of: "private nonisolated static func resolveNativeMTPLaunchPlan"))
        let mtpJSONRead = try #require(
            runtime.range(of: "Data(contentsOf:", range: mtpStart.lowerBound ..< runtime.endIndex)
        )
        let mtpFastPath = try #require(
            runtime.range(
                of: "ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(modelName, configData: configData)",
                range: mtpJSONRead.upperBound ..< runtime.endIndex
            )
        )
        #expect(mtpJSONRead.lowerBound < mtpFastPath.lowerBound)
    }

    @Test("MTP bundles auto-resolve vmlx tuning into load and generation")
    func mtpBundlesAutoResolveVMLXTuningIntoLoadAndGeneration() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(runtime.contains("MTPBundleInspector.inspect("))
        let loadSettingsStart = try #require(runtime.range(of: "let serverSettings: VMLXServerRuntimeSettings = {"))
        let loadSettingsEnd = try #require(runtime.range(
            of: "Self.applyPerformancePolicy(serverSettings)", range: loadSettingsStart.upperBound ..< runtime.endIndex))
        let loadSettings = String(runtime[loadSettingsStart.lowerBound ..< loadSettingsEnd.lowerBound])
        #expect(loadSettings.contains("var settings = ServerRuntimeSettingsStore.snapshot()"))
        #expect(loadSettings.contains("if let mtp { settings.mtp = mtp }"))
        #expect(loadSettings.contains("return settings"))
        #expect(runtime.contains("settings: serverSettings"))
        #expect(!runtime.contains("settings.mtp.mode = .auto"))
        #expect(runtime.contains("resolvedMTPLaunch("))
        #expect(runtime.contains("resolvedLoadConfiguration("))
        #expect(runtime.contains("resolvedMTPDraftStrategy("))
        #expect(runtime.contains("resolvedModelConfiguration("))
        #expect(runtime.contains("configuration: serverSettings.resolvedModelConfiguration("))
        #expect(runtime.contains("var loadConfiguration = mtpPlan.loadConfiguration"))
        #expect(runtime.contains("loadConfiguration: loadConfiguration"))
        #expect(runtime.contains("draftStrategy: mtpPlan.draftStrategy"))
        #expect(
            runtime.contains(
                "requestStrategy = try holder.nativeMTPAdmission.requestStrategy(loaded: holder.draftStrategy, mtp: cfg.mtp)"
            )
        )
        #expect(runtime.contains("draftStrategy: requestStrategy"))
        #expect(runtime.contains("params.draftStrategy = draftStrategy"))
        #expect(adapter.contains("draftStrategy: MLXLMCommon.DraftStrategy?"))
        #expect(adapter.contains("draftStrategy: draftStrategy"))

        let mtpSection = try Self.source("Views/Settings/ServerSettings/MTPSection.swift")
        #expect(mtpSection.contains("status: .engineReady"))
        #expect(!mtpSection.contains("status: .needsBridge"))

        let diagnosticsSnapshot = try Self.source("Services/ModelRuntime/BatchDiagnosticsSnapshot.swift")
        #expect(diagnosticsSnapshot.contains("nativeMTPDepthSummary"))
        #expect(diagnosticsSnapshot.contains("configuredEngineCapacity"))
        #expect(diagnosticsSnapshot.contains("engineCapacitySummary"))
        #expect(diagnosticsSnapshot.contains("prefixHits"))
        #expect(diagnosticsSnapshot.contains("pagedEvictions"))
        #expect(diagnosticsSnapshot.contains("ssmCompanionReDerives"))

        let diagnosticsView = try Self.source("Views/Settings/ServerSettings/BatchDiagnosticsView.swift")
        #expect(diagnosticsView.contains("\"Native MTP\""))
        #expect(diagnosticsView.contains("\"Configured engine capacity\""))
        #expect(diagnosticsView.contains("\"Prefix hits / misses\""))
        #expect(diagnosticsView.contains("\"Paged evictions\""))
        #expect(diagnosticsView.contains("\"SSM hits / misses / re-derives\""))

        let httpHandler = try Self.source("Networking/HTTPHandler.swift")
        #expect(httpHandler.contains("\"draft_strategy\""))
        #expect(httpHandler.contains("\"native_mtp_depth\""))
        #expect(httpHandler.contains("\"native_mtp_status\""))
        #expect(httpHandler.contains("\"native_mtp_reason\""))
        #expect(!httpHandler.contains("\"mlx_press\""))
        #expect(httpHandler.contains("\"generation_defaults\""))
        #expect(httpHandler.contains("\"last_effective_generation\""))
        #expect(httpHandler.contains("\"stage\": settings.stage"))
        #expect(httpHandler.contains("summary.generationDefaults"))
        #expect(httpHandler.contains("effective.modelDefaults"))
        #expect(!httpHandler.contains("LocalGenerationDefaults.defaults(forModelId: summary.name)"))
        #expect(httpHandler.contains("lastEffectiveGenerationSettingsSnapshot()"))
        #expect(httpHandler.contains("path == \"/admin/generation-settings\""))
        #expect(httpHandler.contains("handleGenerationSettingsEndpoint("))
        #expect(httpHandler.contains("\"generation_defaults_by_model\""))
        #expect(httpHandler.contains("\"last_effective_generation_by_model\""))
        #expect(httpHandler.contains("It intentionally avoids `ModelRuntime`"))

        #expect(adapter.contains("recordPendingEffectiveGenerationSettings("))
        #expect(adapter.contains("stage: \"pending_preload\""))
        #expect(adapter.contains("stage: \"submitted_to_batch_engine\""))
        #expect(runtime.contains("MLXBatchAdapter.recordPendingEffectiveGenerationSettings("))
        #expect(runtime.contains("generationDefaults: LocalGenerationDefaults.load(fromDirectory: localURL)"))
        #expect(runtime.contains("modelDefaults: holder.generationDefaults"))
        #expect(adapter.contains("LocalGenerationDefaults.defaults(forModelId: modelId)"))
        #expect(!adapter.contains("LocalGenerationDefaults.defaults(forModelId: modelName)"))
    }

    @Test("admin cache stats exposes resolved and per-load memory safety status")
    func adminCacheStatsExposesResolvedMemorySafetyStatus() throws {
        let httpHandler = try Self.source("Networking/HTTPHandler.swift")
        let runtimeSettingsTests = try Self.source("Tests/Networking/ServerRuntimeSettingsStoreTests.swift")

        #expect(httpHandler.contains("@preconcurrency import MLXLMCommon"))
        #expect(httpHandler.contains("let runtimeSettings = ServerRuntimeSettingsStore.snapshot()"))
        #expect(httpHandler.contains("let memoryStatus = MemoryStatus.snapshot()"))
        #expect(httpHandler.contains("ServerRuntimeSettingsStore.resolvedMemorySafetyPlan("))
        #expect(httpHandler.contains("\"memory_safety\""))
        #expect(httpHandler.contains("\"mode\": memorySafety.mode.rawValue"))
        #expect(httpHandler.contains("\"slider\": memorySafety.slider"))
        #expect(httpHandler.contains("\"allowed\": plan.blockingIssues.isEmpty"))
        #expect(httpHandler.contains("\"load_configuration\": loadConfigurationJSONObject(plan.loadConfiguration)"))
        #expect(httpHandler.contains("\"deepseek_v4_activation_qat\""))
        #expect(httpHandler.contains("\"memory_status\": memoryStatusJSONObject(memoryStatus)"))
        #expect(httpHandler.contains("\"warnings\": plan.warnings"))
        #expect(httpHandler.contains("\"blocking_issues\": plan.blockingIssues.map(settingsIssueJSONObject)"))
        #expect(httpHandler.contains("lastMemorySafetyLoadDecisionSnapshot()"))
        #expect(httpHandler.contains("\"last_load_decision\""))
        #expect(httpHandler.contains("\"estimated_working_set_bytes\""))
        #expect(!httpHandler.contains("jangPressPolicyJSONObject"))
        #expect(!httpHandler.contains("JangPressPolicy"))
        #expect(!httpHandler.contains("\"cold_fraction\""))
        #expect(!httpHandler.contains("throw LoadRefusedError("))

        #expect(runtimeSettingsTests.contains("memorySafety.mode == .safeAuto"))
        #expect(runtimeSettingsTests.contains("memorySafety.slider == 2"))
    }

    @Test("admin cache stats exposes a read-only storage location standards block")
    func adminCacheStatsExposesStorageLocationStandards() throws {
        let httpHandler = try Self.source("Networking/HTTPHandler.swift")
        let standards = try Self.source("Utils/StorageLocationStandards.swift")

        #expect(
            httpHandler.contains("\"storage_locations\": Self.storageLocationsJSONObject()")
        )
        #expect(httpHandler.contains("StorageLocationStandards.currentReport()"))

        // The audit surface is diagnostics-only for #1422: it must classify
        // and report, never migrate. Pin both the stable reason codes and the
        // absence of any filesystem mutation in the audit module.
        #expect(standards.contains("case homeDotDirectory = \"home_dot_directory\""))
        #expect(standards.contains("\"root_home_dot_directory_not_apple_spec\""))
        #expect(standards.contains("\"legacy_application_support_root_present\""))
        #expect(standards.contains("\"migration_decision_pending\""))
        #expect(standards.contains("\"spec_compliant\""))
        #expect(standards.contains("legacyApplicationSupportFolderName = \"com.dinoki.osaurus\""))
        #expect(!standards.contains("copyItem"))
        #expect(!standards.contains("moveItem"))
        #expect(!standards.contains("removeItem"))
        #expect(!standards.contains("createDirectory"))
    }

    @Test("ModelRuntime does not repair reasoning parser output")
    func modelRuntimeDoesNotRepairReasoningParserOutput() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let scrubberPath = Self.packageRoot()
            .appendingPathComponent("Services/ModelRuntime/ThinkTagScrubber.swift")
            .path

        #expect(!FileManager.default.fileExists(atPath: scrubberPath))
        #expect(!runtime.contains("ThinkTagScrubber"))
        #expect(!runtime.contains(".scrub("))
        #expect(!runtime.contains("scrubber.flush"))
        #expect(runtime.contains("case .reasoning(let s):"))
        #expect(runtime.contains("StreamingReasoningHint.encode(s)"))
    }

    @Test("Chat UI routes parsed reasoning only through the typed reasoning event")
    func chatUIRoutesParsedReasoningOnlyThroughReasoningSentinel() throws {
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        let processor = try Self.source("Utils/StreamingDeltaProcessor.swift")

        let reasoningDecode = try #require(chatView.range(of: "case .reasoningDelta(let reasoning) = event"))
        let receiveReasoning = try #require(chatView.range(of: "processor.receiveReasoning(reasoning)"))
        let contentDelta = try #require(chatView.range(of: "processor.receiveDelta(delta)"))
        #expect(reasoningDecode.lowerBound < receiveReasoning.lowerBound)
        #expect(receiveReasoning.lowerBound < contentDelta.lowerBound)
        #expect(!chatView.contains("processor.receiveDelta(reasoning)"))
        #expect(!chatView.contains("reasoning.contains(\"thought\")"))
        #expect(!chatView.contains("reasoning.contains(\"<|channel>"))

        let receiveStart = try #require(processor.range(of: "func receiveReasoning(_ text: String)"))
        let receiveEnd = try #require(
            processor.range(
                of: "    }\n\n    /// Force-flush",
                range: receiveStart.upperBound ..< processor.endIndex
            )
        )
        let receiveBody = String(processor[receiveStart.lowerBound ..< receiveEnd.upperBound])
        #expect(receiveBody.contains("appendThinking(text)"))
        #expect(!receiveBody.contains("appendContent"))
        #expect(!receiveBody.contains("<think"))
        #expect(!receiveBody.contains("<|channel"))
        #expect(!receiveBody.contains("thought"))
    }

    @Test("ChatEngine stream wrapper does not accumulate reasoning sentinels as visible response text")
    func chatEngineStreamWrapperKeepsReasoningOutOfVisibleAccumulator() throws {
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")
        let reasoningDecode = try #require(
            chatEngine.range(of: "if case .reasoning(let reasoning) = event")
        )
        let yieldReasoning = try #require(
            chatEngine.range(
                of: "continuation.yield(element)\n                        continue",
                range: reasoningDecode.upperBound ..< chatEngine.endIndex
            )
        )
        let visibleAppend = try #require(chatEngine.range(of: "responseAccumulator.append(delta)"))
        let textEstimate = try #require(chatEngine.range(of: "let estimated = TokenEstimator.estimate(delta)"))

        #expect(reasoningDecode.lowerBound < yieldReasoning.lowerBound)
        #expect(yieldReasoning.lowerBound < visibleAppend.lowerBound)
        #expect(yieldReasoning.lowerBound < textEstimate.lowerBound)
        #expect(chatEngine.contains("if let text = StreamingReasoningHint.decode(delta) { return .reasoning(text) }"))
        #expect(chatEngine.contains("case .reasoningDelta(let text): return .reasoning(text)"))
        let textGuard = try #require(chatEngine.range(of: "guard case .text(let delta) = event else { continue }"))
        #expect(textGuard.lowerBound < visibleAppend.lowerBound)
    }

    @Test("ChatEngine completeChat preserves reasoning_content before generic sentinel filtering")
    func chatEngineCompleteChatPreservesReasoningContentBeforeSentinelFiltering() throws {
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")

        let toolStreamStart = try #require(chatEngine.range(of: "let stream = try await toolSvc.streamWithTools("))
        let toolResponseStart = try #require(
            chatEngine.range(
                of: "let outputTokens = toolStepTokenCount ?? TokenEstimator.estimate(text + reasoning)",
                range: toolStreamStart.upperBound ..< chatEngine.endIndex
            )
        )
        let toolSlice = chatEngine[toolStreamStart.lowerBound ..< toolResponseStart.lowerBound]
        let toolReasoning = try #require(
            toolSlice.range(of: "if let reasoningDelta = StreamingReasoningHint.decode(delta)")
        )
        let toolSentinel = try #require(toolSlice.range(of: "if StreamingToolHint.isSentinel(delta)"))
        #expect(toolReasoning.lowerBound < toolSentinel.lowerBound)

        let plainStreamStart = try #require(chatEngine.range(of: "let stream = try await service.streamDeltas("))
        let plainResponseStart = try #require(
            chatEngine.range(
                of: "let outputTokens = authoritativeOutputTokens",
                range: plainStreamStart.upperBound ..< chatEngine.endIndex
            )
        )
        let plainSlice = chatEngine[plainStreamStart.lowerBound ..< plainResponseStart.lowerBound]
        let plainReasoning = try #require(
            plainSlice.range(of: "if let reasoningDelta = StreamingReasoningHint.decode(delta)")
        )
        let plainSentinel = try #require(plainSlice.range(of: "if StreamingToolHint.isSentinel(delta)"))
        #expect(plainReasoning.lowerBound < plainSentinel.lowerBound)

        #expect(chatEngine.contains("reasoning_content: reasoning.isEmpty ? nil : reasoning"))
    }

    @Test("ModelRuntime wires idle residency around model leases")
    func modelRuntimeWiresIdleResidencyAroundLeases() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let manager = try Self.source("Services/ModelRuntime/ModelResidencyManager.swift")
        #expect(runtime.contains("ModelResidencyManager.shared.markActive(modelName: modelName)"))
        #expect(runtime.contains("await markModelActiveForResidency(holder.name)"))
        #expect(runtime.contains("private func scheduleIdleResidency(for modelName: String) async"))
        #expect(runtime.contains("ServerConfigurationStore.load()?.modelIdleResidencyPolicy"))
        #expect(runtime.contains("ModelResidencyManager.shared.scheduleIdleUnload"))
        #expect(runtime.contains("ModelLease.shared.count(for: name)"))
        #expect(runtime.contains("await ModelResidencyManager.shared.cancel(modelName: name)"))
        #expect(runtime.contains("await ModelResidencyManager.shared.cancelAll()"))
        let scheduleBody = try Self.functionBody("private func scheduleIdleResidency(", in: runtime)
        #expect(scheduleBody.contains("residentMetadata[modelName]?.childOwnershipToken != nil"))
        #expect(scheduleBody.contains("Self.resolvedIdleResidencyPolicy("))
        #expect(manager.contains("guard await leaseCount(modelName) == 0"))
        #expect(manager.contains("guard await isResident(modelName)"))

        // Exact/owned teardown lives in the claimed helper so handoff ABA
        // guards and idle-decision commit ordering share one destructive path.
        let unloadBody = try Self.functionBody("private func unloadClaimed(", in: runtime)
        let idleBranch = try #require(unloadBody.range(of: "if reason == .idlePolicy, let idleDecisionID"))
        let finalDecisionGate = try #require(
            unloadBody.range(
                of: "guard inFlightIdleResidencyDecisions[name] == idleDecisionID else {",
                range: idleBranch.upperBound ..< unloadBody.endIndex
            )
        )
        let commit = try #require(
            unloadBody.range(
                of: "committedIdleResidencyDecisions[name] = idleDecisionID",
                range: finalDecisionGate.upperBound ..< unloadBody.endIndex
            )
        )
        let idleShutdown = try #require(
            unloadBody.range(
                of: "await MLXBatchAdapter.Registry.shared.shutdownEngine(for: name)",
                range: commit.upperBound ..< unloadBody.endIndex
            )
        )
        #expect(finalDecisionGate.lowerBound < commit.lowerBound)
        #expect(commit.lowerBound < idleShutdown.lowerBound)
        let precommit = unloadBody[idleBranch.lowerBound ..< commit.lowerBound]
        #expect(precommit.components(separatedBy: "residentMetadata[name]?.childOwnershipToken == nil").count == 3)

        let markActiveBody = try Self.functionBody(
            "private func markModelActiveForResidency(",
            in: runtime
        )
        let committedWait = try #require(markActiveBody.range(of: "await teardown.task.value"))
        let cancelPrecommit = try #require(
            markActiveBody.range(
                of: "inFlightIdleResidencyDecisions.removeValue(forKey: modelName)"
            )
        )
        let managerMark = try #require(
            markActiveBody.range(of: "await ModelResidencyManager.shared.markActive")
        )
        #expect(committedWait.lowerBound < managerMark.lowerBound)
        #expect(cancelPrecommit.lowerBound < managerMark.lowerBound)
    }

    /// The previous turn's idle timer must not unload the model while a new chat turn is still in preflight: the
    /// turn's task takes its residency hold before any other work, and the hold re-resolves the idle policy (which
    /// drops the pending timer) only after it is registered.
    @Test("a chat turn holds its model before its preflight starts")
    func chatTurnHoldsItsModelBeforePreflight() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        let beginBody = try Self.functionBody("func beginTurnResidencyHold(", in: runtime)
        let register = try #require(beginBody.range(of: "conversationHolds.register(hold, model: name)"))
        let reschedule = try #require(beginBody.range(of: "await scheduleIdleResidency(for: name)"))
        #expect(register.lowerBound < reschedule.lowerBound)

        let taskStart = try #require(chatView.range(of: "currentTask = Task { @MainActor [weak self] in"))
        let hold = try #require(
            chatView.range(
                of: "await ModelRuntime.shared.beginTurnResidencyHold(modelName: turnModelId)",
                range: taskStart.upperBound ..< chatView.endIndex))
        let release = try #require(
            chatView.range(
                of: "await ModelRuntime.shared.releaseConversationResidencyHold(turnHold)",
                range: hold.upperBound ..< chatView.endIndex))
        let firstWork = try #require(
            chatView.range(of: "ChatTurnGenerationControls.captureForSend(", range: taskStart.upperBound ..< chatView.endIndex))
        #expect(hold.lowerBound < firstWork.lowerBound)
        #expect(release.lowerBound < firstWork.lowerBound, "released from a defer at the top of the task")
    }

    @Test("RuntimeConfig snapshot does not hop to MainActor before model load")
    func runtimeConfigSnapshotAvoidsMainActorPreLoadHop() throws {
        let config = try Self.source("Services/ModelRuntime/RuntimeConfig.swift")

        #expect(!config.contains("ServerController.sharedConfiguration()"))
        #expect(!config.contains("MainActor.run"))
        #expect(config.contains("diskBackedServerConfiguration()"))
        #expect(config.contains("OsaurusPaths.serverConfigFile()"))
    }

    @Test("UI and health expose model idle residency")
    func uiAndHealthExposeModelIdleResidency() throws {
        let settings = try Self.source(
            "Views/Settings/ServerSettings/ModelResidencySection.swift"
        )
        let health = try Self.source("Networking/HTTPHandler.swift")
        let windows = try Self.source("Managers/Chat/ChatWindowManager.swift")

        // Eviction + idle residency live in the Server → Settings
        // tab's per-section file `ModelResidencySection`.
        #expect(settings.contains("modelIdleResidencyPolicy"))
        #expect(settings.contains("Unload Model"))
        #expect(settings.contains("Idle Limit"))
        #expect(settings.contains("Load Model While Typing"))
        #expect(settings.contains("ModelIdleResidencyPolicy.presets"))
        #expect(health.contains("\"resident_models\": residentModels"))
        #expect(health.contains("\"idle_unload_at\""))
        #expect(health.contains("\"idle_seconds_remaining\""))
        #expect(windows.contains("modelIdleResidencyPolicy"))
        let focusBody = try Self.functionBody(
            "fileprivate func windowDidBecomeKey(id: UUID)",
            in: windows
        )
        #expect(focusBody.contains("windowStates[id]?.session.notifySessionBecameActive()"))
        let activationBody = try Self.functionBody(
            "func notifySessionBecameActive()",
            in: try Self.source("Services/Chat/ChatSessionWarmup.swift")
        )
        #expect(activationBody.contains("handleSessionBecameActive(session: self)"))
        let warmup = try Self.source("Services/Chat/ChatWarmupController.swift")
        let activationRearmBody = try Self.functionBody(
            "func handleSessionBecameActive(",
            in: warmup
        )
        // Focus refreshes the residency dot from the atomic activation
        // snapshot and schedules nothing (lazy loading).
        #expect(activationRearmBody.contains("sessionActivation = Task"))
        #expect(
            activationRearmBody.contains(
                "let activation = await self.chatActivationResidencySnapshot(selectedModel)"
            )
        )
        #expect(activationRearmBody.contains("self.sessionActivationID == id"))
        #expect(activationRearmBody.contains("self.switchEpoch == epoch"))
        #expect(activationRearmBody.contains("activation.residency"))
        #expect(activationRearmBody.contains("allowDuplicateRevision: true"))
        #expect(!activationRearmBody.contains("scheduleWarmup("))
        let removalRecoveryBody = try Self.functionBody(
            "func handleRuntimeResidencyChanged(",
            in: warmup
        )
        #expect(removalRecoveryBody.contains("snapshot: ModelRuntimeResidencySnapshot"))
        #expect(
            removalRecoveryBody.contains(
                "guard acceptResidencySnapshot(snapshot, selectedModel: selectedModel) else { return }"
            )
        )
        #expect(!removalRecoveryBody.contains("scheduleWarmup("))
        let revisionGateBody = try Self.functionBody(
            "private func acceptResidencySnapshot(",
            in: warmup
        )
        #expect(revisionGateBody.contains("snapshot.revision < lastResidencyRevision"))
        #expect(
            revisionGateBody.contains(
                "snapshot.revision == lastResidencyRevision, !allowDuplicateRevision"
            )
        )
        #expect(revisionGateBody.contains("lastResidencyRevision = max("))
        let activeWindowBody = try Self.functionBody(
            "func isChatWindowActive(id: UUID)",
            in: windows
        )
        #expect(activeWindowBody.contains("NSApp.isActive"))
        #expect(activeWindowBody.contains("window.isVisible && window.isKeyWindow"))
        let chatView = try Self.source("Views/Chat/ChatView.swift")
        #expect(chatView.contains("ChatWindowManager.shared.isChatWindowActive"))
        #expect(chatView.contains("warmupController.handleRuntimeResidencyChanged("))
        // Window close must branch on the full policy: immediate GC for
        // `.immediately`, short-grace acceleration for `.automatic` and `.afterSeconds`
        // (chat-sourced models only, with a fire-time reopen guard), and no
        // action for `.never`.
        #expect(windows.contains("case .immediately:"))
        #expect(windows.contains("await ModelRuntime.shared.unloadModelsNotIn(active, cause: .windowClosed)"))
        #expect(windows.contains("case .automatic, .afterSeconds:"))
        #expect(windows.contains("accelerateIdleUnloadAfterChatClose"))
        #expect(
            windows.contains("let found = ModelManager.findInstalledModelFromCache(named: model)")
                && windows.contains("return found.name"),
            "Chat UI active-model cleanup must use ModelRuntime's canonical repo-tail cache key, not the raw picker id (cache-only lookup: this runs on the main actor)."
        )
    }

    /// A dispatched background run (schedule, plugin, HTTP dispatch, watcher)
    /// must release its residency claim when it reaches a terminal state and
    /// re-arm warm-up on the active chat window. Without this, the finished
    /// run's model sat resident until the full idle policy expired while every
    /// speculative chat warm-up was refused ("a different model is resident"),
    /// leaving an open chat cold indefinitely.
    @Test("background task completion releases residency and refreshes the chat residency dot")
    func backgroundTaskCompletionReleasesResidencyAndRearmsWarmup() throws {
        let tasks = try Self.source("Managers/BackgroundTaskManager.swift")

        // Both terminal funnels must trigger the release: completion/failure
        // and cancellation.
        let completedBody = try Self.functionBody(
            "private func markCompleted(",
            in: tasks
        )
        #expect(completedBody.contains("releaseResidencyAndRearmChatWarmup(after: state)"))
        let cancelBody = try Self.functionBody(
            "public func cancelTask(",
            in: tasks
        )
        #expect(cancelBody.contains("finishChatCancellation(state, stopSession: true)"))
        let streamingBody = try Self.functionBody(
            "private func handleChatStreamingChange(",
            in: tasks
        )
        #expect(streamingBody.contains("state.chatSession?.stopRequested == true"))
        #expect(streamingBody.contains("finishChatCancellation(state, stopSession: false)"))
        let cancellationBody = try Self.functionBody(
            "private func finishChatCancellation(",
            in: tasks
        )
        #expect(cancellationBody.contains("releaseResidencyAndRearmChatWarmup(after: state)"))

        let releaseBody = try Self.functionBody(
            "private func releaseResidencyAndRearmChatWarmup(",
            in: tasks
        )
        #expect(releaseBody.contains("state.runtimeSource.inferenceSource"))
        #expect(!releaseBody.contains("taskSource != .chatUI"))
        #expect(releaseBody.contains("accelerateIdleUnloadAfterBackgroundTaskCompleted"))
        #expect(releaseBody.contains("ChatWindowManager.shared.activeLocalModelNames()"))
        #expect(releaseBody.contains("rearmChatWarmupAfterBackgroundWork()"))

        // The runtime side keeps every chat-close protection: policy gate,
        // source-class ownership, keep-set, lease drain, pending idle
        // decision, and the fire-time re-check.
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let acceleratedReleaseBody = try Self.functionBody(
            "func accelerateIdleUnloadAfterBackgroundTaskCompleted(",
            in: runtime
        )
        #expect(!acceleratedReleaseBody.contains("guard taskSource != .chatUI else { return }"))
        #expect(acceleratedReleaseBody.contains("guard Self.releasesForReasons(policy) else { return }"))
        #expect(acceleratedReleaseBody.contains("guard !activeNames.contains(name) else { return }"))
        #expect(
            acceleratedReleaseBody.contains("guard lastUseSource[name] == taskSource else { return }")
        )
        #expect(acceleratedReleaseBody.contains("ModelLease.shared.count(for: name) == 0"))
        #expect(acceleratedReleaseBody.contains("pendingIdleResidencyDecisions[name]"))
        #expect(acceleratedReleaseBody.contains("shouldStillUnload"))

        // Only the visible key chat re-arms; hidden windows warm on focus.
        let windows = try Self.source("Managers/Chat/ChatWindowManager.swift")
        let rearmBody = try Self.functionBody(
            "func rearmChatWarmupAfterBackgroundWork()",
            in: windows
        )
        #expect(rearmBody.contains("isChatWindowActive(id: id)"))
        #expect(rearmBody.contains("notifySessionBecameActive()"))

        // Lazy loading: a freed slot never rewarms the chat; the residency
        // notification only refreshes the dot.
        let warmup = try Self.source("Services/Chat/ChatWarmupController.swift")
        let removalBody = try Self.functionBody(
            "func handleRuntimeResidencyChanged(",
            in: warmup
        )
        #expect(!removalBody.contains("scheduleWarmup("))
        #expect(removalBody.contains("acceptResidencySnapshot(snapshot, selectedModel: selectedModel)"))
    }

    @Test("Settings sidebar keeps bounded navigation rows accessibility-stable")
    func settingsSidebarUsesEagerRowsForAccessibility() throws {
        let sidebar = try Self.source("Views/Management/SidebarNavigation.swift")
        let start = try #require(sidebar.range(of: "var itemList: some View"))
        let end = try #require(
            sidebar.range(of: "func sectionHeader(", range: start.upperBound ..< sidebar.endIndex)
        )
        let itemList = String(sidebar[start.lowerBound ..< end.lowerBound])

        #expect(itemList.contains("VStack("))
        #expect(!itemList.contains("LazyVStack("))
        #expect(itemList.contains("proxy.scrollTo(newValue"))
    }

    @Test("Local bundle config readers preserve discovered bundle paths")
    func localBundleConfigReadersPreserveDiscoveredBundlePaths() throws {
        let defaults = try Self.source("Services/LocalGenerationDefaults.swift")
        let reasoning = try Self.source("Services/LocalReasoningCapability.swift")
        let manager = try Self.source("Managers/Model/ModelManager.swift")

        #expect(manager.contains("findInstalledMLXModel(named name: String) -> MLXModel?"))
        #expect(manager.contains("MLXModel.localDirectory"))
        #expect(defaults.contains("ModelManager.findInstalledMLXModel(named: modelId)"))
        #expect(defaults.contains("ModelManager.findInstalledMLXModelFromCache(named: modelId)"))
        #expect(defaults.contains("return found?.localDirectory"))
        #expect(defaults.contains("readSmallConfigFile"))
        #expect(!defaults.contains("Data(contentsOf:"))
        #expect(!defaults.contains("parts.reduce(base)"))
        #expect(reasoning.contains("ModelManager.findInstalledMLXModel(named: modelId)"))
        #expect(reasoning.contains("ModelManager.findInstalledMLXModelFromCache(named: modelId)"))
        #expect(reasoning.contains("return found?.localDirectory"))
        #expect(reasoning.contains("readSmallConfigFile"))
        #expect(!reasoning.contains("Data(contentsOf:"))
        #expect(!reasoning.contains("String(contentsOf:"))
        #expect(!reasoning.contains("parts.reduce(base)"))
    }

    @Test("Resident same-model turns do not flash model-loading UI")
    func residentSameModelTurnsDoNotFlashModelLoadingUI() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(runtime.contains("let needsPreparation = modelCache[modelName].map"))
        #expect(runtime.contains("previous: $0.preparedMTP, next: cfg.mtp, hasLoadedStrategy: $0.draftStrategy != nil"))

        #expect(
            runtime.contains(
                "let shouldReportModelLoad = needsPreparation && !parameters.suppressProgressUI"
            )
        )
        #expect(
            runtime.contains(
                "if shouldReportModelLoad {\n            InferenceProgressManager.shared.modelLoadWillStartAsync(\n                sessionID: parameters.sessionId,"
            )
        )
        #expect(
            runtime.contains(
                "if shouldReportModelLoad {\n            InferenceProgressManager.shared.modelLoadDidFinishAsync(sessionID: parameters.sessionId)"
            )
        )
        #expect(
            runtime.contains("must not flash the UI back to\n        // \"Loading Model...\" on every message"),
            "Hot resident chat turns must not emit the model-loading phase; users read that as a reload."
        )
    }

    @Test("Agent-loop evals preserve bundle-native sampling defaults")
    func agentLoopEvalsPreserveBundleNativeSamplingDefaults() throws {
        let evaluator = try Self.source("Services/Context/AgentLoopEvaluator.swift")
        let requestTypes = try Self.source("Services/Inference/ResponsesInferenceRequest.swift")
        let requestStart = try #require(evaluator.range(of: "func makeRequest("))
        let requestEnd = try #require(evaluator.range(of: "func diagnosticPreview(", range: requestStart.upperBound ..< evaluator.endIndex))
        let makeRequest = String(evaluator[requestStart.lowerBound ..< requestEnd.lowerBound])

        #expect(
            makeRequest.contains("var request = ResponsesInferenceRequest(model: resolvedModel, input: messages)")
                && requestTypes.contains("var temperature: Float? = nil")
                && !makeRequest.contains("request.generation.temperature ="),
            "Agent-loop evals must leave temperature unspecified so the active bundle config wins."
        )
        #expect(
            evaluator.contains("request.context.samplingParametersAreImplicit = true"),
            "Agent-loop evals must mark omitted sampling parameters as implicit, matching real chat."
        )
        for (field, declaration) in [
            ("topP", "var topP: Float? = nil"), ("topK", "var topK: Int? = nil"),
        ] {
            #expect(requestTypes.contains(declaration))
            #expect(!makeRequest.contains("request.generation.\(field) ="),
                "The eval harness must preserve the bundle's omitted \(field) default")
        }
        #expect(makeRequest.contains("request.generation.maxOutputTokens = resolvedMaxTokens"),
            "Explicit diagnostic output budgets must still reach the runtime")
        #expect(
            !evaluator.contains("temperature: 0.0"),
            "The eval harness must not silently force greedy decoding for bundles tuned for sampling."
        )
        #expect(
            evaluator.contains("ChatExecutionContext.$currentModelName.withValue(resolvedModel)"),
            "Agent-loop tools must see the exact invoking parent model so residency handoff stays production-equivalent."
        )
        let runStart = try #require(evaluator.range(of: "    public static func run("))
        let runEnd = try #require(evaluator.range(of: "    static func runConversation(",
            range: runStart.upperBound ..< evaluator.endIndex))
        let publicRun = String(evaluator[runStart.lowerBound ..< runEnd.lowerBound])
        let evaluationScope = try #require(publicRun.range(of:
            "ChatExecutionContext.$inferenceSourceOverride.withValue(inferenceSource)"))
        let wholeConversation = try #require(publicRun.range(of: "await runConversation("))
        let engineConstruction = try #require(publicRun.range(of: "engine: ChatEngine(source: inferenceSource)"))
        #expect(evaluationScope.lowerBound < wholeConversation.lowerBound)
        #expect(wholeConversation.lowerBound < engineConstruction.lowerBound)
        let dispatch = try Self.source("Services/AgentDelegation/AgentDelegationDispatcher.swift")
        let background = try Self.source("Managers/BackgroundTaskManager.swift").filter { !$0.isWhitespace }
        let execution = try Self.source("Folder/ChatExecutionContext.swift")
        let engine = try Self.source("Services/Chat/ChatEngine.swift")
        func unwrapped(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        #expect(
            evaluator.contains("static let inferenceSource: RequestSource = .evaluation")
                && evaluator.contains("let sessionSource: SessionSource = .chat")
                && evaluator.contains("ChatExecutionContext.$currentSessionSource.withValue(")
                && dispatch.contains("request.inferenceSourceOverride = ChatExecutionContext.inferenceSourceOverride")
                && background.contains(unwrapped("ChatExecutionContext.$inferenceSourceOverride.withValue(request.inferenceSourceOverride)"))
                && background.contains(unwrapped("await context.start(prompt: request.prompt, taskIntent: request.taskIntent, generationOverrides: request.generationOverrides)"))
                && execution.contains("source == .chatUI && inferenceSourceOverride == .evaluation ? .evaluation : source")
                && engine.contains("ChatExecutionContext.resolvedInferenceSource(baseInferenceSource)"),
            "The whole evaluation conversation and detached delegated start must carry scoped headless ownership without rewriting persisted Chat/Agent provenance, borrowing HTTP protection or leaving a reused engine sticky."
        )
        #expect(
            evaluator.contains("ChatExecutionContext.$currentEnableThinking.withValue(enableThinking)"),
            "Agent-loop spawned work must inherit the explicit Thinking setting exercised by the eval row."
        )
    }

    @Test("Chat UI sends accumulated history and marks implicit sampling without forcing native MTP")
    func chatUISendsAccumulatedHistoryAndMarksImplicitSamplingWithoutForcingNativeMTP() throws {
        let chatView = try Self.source("Views/Chat/ChatView.swift")

        let buildMessages = try #require(chatView.range(of: "func buildMessages() -> [ChatMessage]"))
        let streamRequest = try #require(chatView.range(of: "var req = ResponsesInferenceRequest("))
        let implicitSampling = try #require(chatView.range(of: "req.context.samplingParametersAreImplicit = true"))

        let builder = chatView[buildMessages.upperBound...]
        let history = try #require(builder.range(of: "for (index, t) in turns.enumerated()"))
        // Folder availability can change between iterations. Each request still
        // starts with the composed system prefix, before accumulated history.
        let prefix = builder[..<history.lowerBound]
        let composed = try #require(prefix.range(of: "var prompt = sys"))
        #expect(
            prefix[composed.upperBound...].contains(
                #"if !prompt.isEmpty { msgs.append(ChatMessage(role: "system", content: prompt)) }"#
            ),
            "Chat UI request history must retain the composed system/context prefix."
        )
        // Indentation-tolerant regex: the loop body must (a) gate the
        // append on the optional return from `turnToMessage`, and (b)
        // forward the resulting message via `msgs.append(msg)`. Pinning
        // the exact whitespace was fragile — wrapping the surrounding
        // closure in another layer (as Phase A/B did) silently broke
        // the literal even though the contract was preserved.
        let appendRegex = try NSRegularExpression(
            pattern:
                #"if let msg = turnToMessage\(\s*t, isLastTurn: isLastTurn, isLatestUserTurn: t\.id == latestUserTurnId\)\s*\{\s+msgs\.append\(msg\)\s+\}"#
        )
        let appendNSRange = NSRange(chatView.startIndex ..< chatView.endIndex, in: chatView)
        #expect(
            appendRegex.firstMatch(in: chatView, range: appendNSRange) != nil,
            "Every non-empty prior user/assistant/tool turn should be converted into ChatMessage history."
        )
        #expect(buildMessages.lowerBound < streamRequest.lowerBound)
        #expect(streamRequest.lowerBound < implicitSampling.lowerBound)
        #expect(
            chatView.contains("temperature: effectiveTemp"),
            "The UI may pass the agent/profile temperature, but implicit sampling must be preserved by the runtime rather than rewritten to greedy native-MTP defaults."
        )
        #expect(
            chatView.contains(
                "tools: iterationToolSpecs.isEmpty ? nil : iterationToolSpecs"
            ),
            "Chat UI should send the current run schema, including tools loaded for the next iteration."
        )
        #expect(
            Self.chatToolChoiceComesFromPolicy(chatView)
                && chatView.contains("toolChoice: requestedToolChoice"),
            "Chat UI should route explicit tool-use prompts through the shared policy instead of hard-coding auto for every tool-enabled turn."
        )
        #expect(
            chatView.contains("tools: iterationToolSpecs,")
                && chatView.contains("taskIntent: taskIntent,")
                && chatView.contains("let resolvedTaskIntent = taskIntent ?? ChatTaskIntent(userText: text)")
                && chatView.contains("attempt: attempt"),
            "Chat UI tool-choice policy must see the current iteration tools, this send's original task provenance, and attempt count so host delivery wrappers cannot force a tool call or repeat the first-turn policy."
        )
        #expect(
            chatView.contains("finalReq.context.samplingParametersAreImplicit = true"),
            "Tool-budget wrap-up calls use the same implicit-sampling contract as normal UI turns."
        )
        #expect(
            chatView.contains("var turnGenerationControls = generationControls")
                && chatView.contains("if !generationControls.hasResolvedReasoning {")
                && chatView.contains("turnGenerationControls = await ChatTurnGenerationControls.captureForSend(")
                && chatView.contains("turnGenerationControls.hasResolvedReasoning = true"),
            "Chat UI must freeze prompt-affecting model controls once at send time, after bounded cold-cache recovery, instead of rereading mutable UI state between tool iterations."
        )
        #expect(
            chatView.contains("turnGenerationControls.apply(to: &req)"),
            "Every normal agent-loop reconstruction must carry the turn's explicit Thinking choice."
        )
        #expect(
            chatView.contains("turnGenerationControls.apply(to: &finalReq)"),
            "The post-budget finalizer must carry the same explicit Thinking choice as the tool loop it closes."
        )
    }

    @Test("Tools settings renders runtime-managed folder and sandbox tools")
    func toolsSettingsShowsRuntimeManagedToolRows() throws {
        let toolsView = try Self.source("Views/Plugin/ToolsManagerView.swift")

        #expect(
            toolsView.contains("@State private var runtimeManagedToolEntries"),
            "Tools settings must keep a visible runtime-managed tool snapshot so folder/sandbox chat tools do not look unavailable."
        )
        #expect(
            toolsView.contains("ToolRegistry.shared.runtimeManagedToolNames")
                && toolsView.contains("ToolRegistry.shared.builtInSandboxToolNamesSnapshot"),
            "Tools settings must source runtime-managed and built-in sandbox tools from ToolRegistry, not plugin/provider catalogs."
        )
        #expect(
            toolsView.contains("builtInNativeToolEntries + runtimeManagedToolEntries"),
            "Runtime-managed tools must render inside the Built-in catalog group so chat-visible folder/sandbox tools never look missing."
        )
        #expect(
            toolsView.contains("RuntimeManagedToolEntryRow")
                && toolsView.contains("badge: sourceBadge(for: entry)")
                && toolsView.contains("return L(\"Sandbox\")")
                && toolsView.contains("return L(\"Folder\")"),
            "Runtime-managed tools must be visible as operational rows with concrete Folder/Sandbox origin badges, without pretending they are normal plugin toggle rows."
        )
        #expect(
            toolsView.contains("rowsByName[$0.name]?.source == .sandboxPlugin")
                && toolsView.contains("union(customTools.map(\\.name))"),
            "The All tab must give custom (sandbox-plugin) tools their own group and exclude them from the built-in fallback so every registered tool has exactly one home."
        )
    }

    @Test("Tools settings caps expanded tool groups to avoid eager scroll layout")
    func toolsSettingsCapsExpandedToolGroups() throws {
        let toolsView = try Self.source("Views/Plugin/ToolsManagerView.swift")

        #expect(
            toolsView.contains("let toolGroupRenderCapValue = 20"),
            "Tools settings must keep a shared per-group render cap so large plugin/provider catalogs do not eagerly lay out every row while scrolling."
        )
        #expect(
            toolsView.contains("private func cappedGroup<Row: View>"),
            "Flat built-in/custom tool groups should use the shared capped renderer."
        )
        #expect(
            toolsView.contains("private var visibleTools: [ToolRegistry.ToolEntry]")
                && toolsView.contains("ShowAllToolsButton("),
            "Plugin and connection cards should cap expanded rows and expose an explicit show-all control."
        )
    }

    @Test("local decode loop keeps tool schemas for parser-side argument validation")
    func localDecodeLoopKeepsToolSchemasForParserValidation() throws {
        let chatEngine = try Self.source("Services/Chat/ChatEngine.swift")
        let protocolErrors = try Self.source("Networking/HTTPProtocolErrors.swift")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        let registry = try Self.source("Tools/ToolRegistry.swift")

        #expect(
            adapter.contains("lmInput = prepared.withToolSchemas(toolsSpec)"),
            "MLXBatchAdapter must carry the same tool schemas from prompt rendering into vmlx's decode loop so DSML/JSON fallback parsing can validate required arguments."
        )
        #expect(
            adapter.contains("toolChoice: toolChoice"),
            "MLXBatchAdapter must pass the resolved tool_choice into prompt preparation so required local tool calls can reach family templates."
        )
        #expect(
            adapter.contains("context[\"tool_choice\"] = \"required\"")
                && adapter.contains("case .required, .function(_)"),
            "Required or named local tool_choice must become template context instead of being reduced to a tools-available-only prompt."
        )
        #expect(
            adapter.contains("context[\"tool_choice_name\"] = toolChoiceName")
                && adapter.contains("private static func requiredToolChoiceName(")
                && adapter.contains("case .function(let target):")
                && adapter.contains("guard let toolsSpec, toolsSpec.count == 1"),
            "Required/named local tool_choice must pass the target tool name into vmlx template context so Nemotron-family required tool templates do not fall back to generic placeholders."
        )
        let tokenizerLoader = try Self.source("Services/ModelRuntime/SwiftTransformersTokenizerLoader.swift")
        #expect(
            tokenizerLoader.contains("let toolChoiceRequired =")
                && tokenizerLoader.contains(
                    "Self.deepseekV4String(additionalContext?[\"tool_choice\"]) == \"required\""
                )
                && tokenizerLoader.contains("toolChoiceRequired: toolChoiceRequired"),
            "DSV4 native prompt rendering must pass required tool_choice into DeepseekV4ChatEncoder so second-turn/named required tool calls keep the DSML must-call directive."
        )
        #expect(
            !tokenizerLoader.contains("dsv4Messages[idx].task = \"action\"")
                && tokenizerLoader.contains("toolChoiceRequired: toolChoiceRequired"),
            "DSV4 required/named tool_choice must pass through the required-template contract; the Swift encoder must not mutate historical messages with task=action. The pinned vMLX fallback may still open the native DSV4 action token at the current assistant generation rail."
        )
        #expect(
            tokenizerLoader.contains("&& upstream.bosToken == Self.dsv4Bos")
                && !tokenizerLoader.contains("convertTokenToId(Self.dsv4Bos)")
                && !tokenizerLoader.contains("convertTokenToId(Self.dsv4Eos)"),
            "DSV4 template routing must require the actual DSV4 BOS token; token-id convertibility is too broad and can misroute Nemotron Omni into DSML placeholders."
        )
        #expect(
            registry.contains("invalidToolArgumentsEnvelope")
                && registry.contains("\"invalid_tool_arguments\""),
            "ToolRegistry must turn parser-side invalid tool arguments into a structured invalid_args envelope instead of executing the tool body."
        )
        #expect(
            chatEngine.contains("private static func requiresLocalToolCall")
                && chatEngine.contains("case .required, .function")
                && chatEngine.contains("The model did not produce a valid required tool call.")
                && chatEngine.contains("suppressed_content_preview"),
            "Required/named local tool_choice turns must fail closed if vMLX reaches EOS without a parsed tool invocation; malformed model prose must not leak as a normal assistant response."
        )
        #expect(
            protocolErrors.contains(#"(error as NSError).domain == "OsaurusToolChoice""#)
                && protocolErrors.contains("return .badRequest")
                && protocolErrors.contains(#"return "invalid_request_error""#),
            "Fail-closed required-tool turns are client/request errors, not generic server crashes."
        )
    }

    @Test("local streamWithTools preserves the complete batch and cache drain")
    func localStreamWithToolsPreservesCompleteBatchAndCacheDrain() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")
        let streamStart = try #require(
            runtime.range(of: "func streamWithTools("),
            "ModelRuntime must retain the local streamWithTools path used by Chat UI streaming."
        )
        let streamEnd = try #require(
            runtime[streamStart.lowerBound...].range(of: "// MARK: - Static helpers"),
            "The streamWithTools source slice should end before static helper declarations."
        )
        let streamWithTools = runtime[streamStart.lowerBound ..< streamEnd.lowerBound]
        let toolCase = try #require(
            streamWithTools.range(of: "case .toolInvocation(let name, let argsJSON):"),
            "ModelRuntime.streamWithTools must handle parsed vMLX toolInvocation events."
        )
        let toolCaseEnd = try #require(
            streamWithTools[toolCase.upperBound...].range(of: "case .completionInfo:"),
            "The invocation case must remain distinct from response completion."
        )
        let invocationCase = streamWithTools[toolCase.lowerBound ..< toolCaseEnd.lowerBound]

        #expect(
            streamWithTools.contains("var completedTools: [ServiceToolInvocation] = []")
                && invocationCase.contains("completedTools.append(")
                && invocationCase.contains("ServiceToolInvocation(toolName: name, jsonArguments: argsJSON)")
                && !invocationCase.contains("continuation.finish(")
                && !invocationCase.contains("publishedTerminal = true"),
            "Each closed invocation must enter the ordered batch without ending or cancelling generation before later calls can arrive."
        )
        #expect(
            invocationCase.contains("continuation.yield(StreamingToolHint.encode(name))")
                && invocationCase.contains("continuation.yield(StreamingToolHint.encodeArgs(argsJSON))")
                && streamWithTools.contains("if publishedTerminal { continue }")
                && streamWithTools.contains("if case .cancelled = termination")
                && streamWithTools.contains("producerTask.cancel()"),
            "The native UI must receive the tool envelope immediately, while only a real consumer cancellation may cancel the engine-owned terminal drain."
        )
        #expect(
            streamWithTools.contains("if !collectCompleteResponse, !completedTools.isEmpty")
                && streamWithTools.contains("try Self.throwIfTools(completedTools, stopReason: terminalStopReason)")
                && streamWithTools.contains("else if !publishedTerminal")
                && runtime.contains("if stopReason == \"length\", !invs.isEmpty")
                && runtime.contains("throw ServiceToolResponseExhausted(toolCallCount: invs.count)"),
            "Native dispatch must classify the whole batch at logical completion, rejecting length-truncated tool responses while retaining clean EOF fallback and the wrapper drain."
        )
    }

    @Test("ModelRuntime does not block model-ready on hidden Hy3 warmup generation")
    func modelRuntimeDoesNotBlockModelReadyOnHy3WarmupGeneration() throws {
        let runtime = try Self.source("Services/ModelRuntime.swift")

        #expect(
            !runtime.contains("runPostLoadWarmupIfNeeded("),
            "ModelRuntime must not await a hidden Hy3 generation inside loadContainer; it makes the UI report first-forward materialization as model loading / TTFT"
        )
        #expect(!runtime.contains("loadContainer: post-load warmup completed"))
        #expect(!runtime.contains("input.additionalContext = [\"reasoning_effort\": \"no_think\"]"))
    }

    @Test("MLXBatchAdapter does not force hidden reasoning defaults")
    func mlxBatchAdapterDoesNotForceHiddenReasoningDefaults() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        let modelService = try Self.source("Services/Inference/ModelService.swift")
        let tokenizerLoader = try Self.source("Services/ModelRuntime/SwiftTransformersTokenizerLoader.swift")
        let reasoningCapability = try Self.source("Services/LocalReasoningCapability.swift")

        #expect(
            adapter.contains("normalizedReasoningEffort != nil || disableThinking != nil"),
            "DSV4 reasoning context should only be synthesized when the client requested reasoning controls."
        )
        #expect(
            !adapter.contains("effort = \"instruct\""),
            "DSV4 must not silently force instruct/no-thinking mode when the request omitted reasoning controls."
        )
        #expect(
            !adapter.contains("context[\"enable_thinking\"] = true\n        return context"),
            "Generic local chat must not silently force enable_thinking=true."
        )
        #expect(
            !adapter.contains(
                "context[\"enable_thinking\"] = hasPositiveReasoningEffort\n            if hasPositiveReasoningEffort"
            ),
            "Family-specific reasoning profiles must not force enable_thinking=false by writing a false boolean when no positive effort was requested."
        )
        let defaultGuard = try #require(
            adapter.range(of: "guard normalizedReasoningEffort != nil || disableThinking != nil else {\n            return context\n        }")
        )
        let firstFamilyOverride = try #require(adapter.range(of: "if DSV4ReasoningProfile.matches(modelId: modelName)"))
        #expect(
            defaultGuard.lowerBound < firstFamilyOverride.lowerBound,
            "Omitted reasoning controls must return the bundle default before any family-specific override, including required-tool turns. Executable MLXBatchAdapterTests cover the returned context."
        )
        let contextStart = try #require(adapter.range(of: "func additionalContext("))
        let beforeDefaultGuard = adapter[contextStart.upperBound ..< defaultGuard.lowerBound]
        for key in ["enable_thinking", "reasoning_effort"] {
            #expect(
                !beforeDefaultGuard.contains("context[\"\(key)\"]"),
                "No family may inject reasoning controls before the omitted-options guard. Explicit overrides remain permitted after it."
            )
        }
        #expect(
            !adapter.contains("dsv4MaxReasoningRepetitionPenalty")
                && !adapter.contains("repeated \"thinking\" token loop"),
            "Decode-loop problems must not be hidden behind DSV4-specific forced repetition-penalty guards."
        )
        #expect(
            adapter.contains("engineDefaults.temperature")
                && !adapter.contains("runtimeTemperature ?? 0.7"),
            "Local chat sampler fallback must use vmlx GenerateParameters defaults, not Osaurus-specific invented temperature defaults."
        )
        #expect(
            adapter.contains("engineDefaults.topP")
                && adapter.contains("engineDefaults.topK")
                && adapter.contains("engineDefaults.minP")
                && !adapter.contains("runtimeTopP ?? 1.0")
                && !adapter.contains("runtimeTopK ?? 0")
                && !adapter.contains("runtimeMinP ?? 0"),
            "Local chat sampler fallback must use vmlx GenerateParameters defaults for topP/topK/minP instead of hardcoded Osaurus literals."
        )
        #expect(
            !adapter.contains("generation.samplingParametersAreImplicit {\n            return true"),
            "Implicit UI sampling must not authorize native-MTP greedy sampler rewrites."
        )
        #expect(
            !adapter.contains("temperature: useNativeMTPGreedyDefaults")
                && !adapter.contains("topP: useNativeMTPGreedyDefaults")
                && !adapter.contains("topK: useNativeMTPGreedyDefaults"),
            "Native-MTP compatibility must be handled by dropping draft mode, not by rewriting sampler parameters."
        )
        #expect(
            modelService.contains("If an acceleration path cannot honor them, it should fall back to"),
            "GenerationParameters.samplingParametersAreImplicit documentation must preserve the no-forced-sampler contract."
        )
        #expect(
            tokenizerLoader.contains("if isGemma {\n                throw error\n            }")
                && !tokenizerLoader.contains("} else if isGemma {\n                ordered = ["),
            "Gemma-family native template runtime errors must not silently fall back to Gemma4 tool/minimal templates."
        )
        #expect(
            !tokenizerLoader.contains("label: \"Gemma4RequiredTool\"")
                && !tokenizerLoader.contains(
                    "Self.requiresToolChoice(adjustedContext),\n            (env[\"VMLX_CHAT_TEMPLATE_FALLBACK_DISABLE\"] ?? \"0\") != \"1\"\n        {\n            return try fallback(\n                label: \"Gemma4"
                ),
            "Gemma4 required/named tool turns must not bypass the model-bundled native template with an Osaurus-forced Gemma4WithTools fallback."
        )
        #expect(
            reasoningCapability.contains("runtime code must not synthesize")
                && !reasoningCapability.contains("streaming prepend-think"),
            "Reasoning capability detection must not document or imply middleware-prepended thinking tags."
        )
    }

    @Test("Inference docs match max-batch hot-resize semantics")
    func inferenceDocsDescribeMaxBatchDefaultsAndHotResize() throws {
        let flags = try Self.source("Services/ModelRuntime/InferenceFeatureFlags.swift")
        let runtimeDoc = try Self.source("../../docs/INFERENCE_RUNTIME.md")
        let featuresDoc = try Self.source("../../docs/FEATURES.md")
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")

        #expect(flags.contains("server-runtime.json"))
        #expect(flags.contains("resolvedBatchEngineMaxBatchSize"))
        #expect(runtimeDoc.contains("Performance/Balanced resolve to `2`"))
        #expect(runtimeDoc.contains("Safe Auto/Strict to `1`"))
        #expect(runtimeDoc.contains("clamped to `[1, 32]`"))
        #expect(runtimeDoc.contains("mutable at runtime"))
        #expect(runtimeDoc.contains("updateMaxBatchSize"))
        #expect(featuresDoc.contains("Performance/Balanced automatically resolve to `2`"))
        #expect(featuresDoc.contains("Safe Auto/Strict to `1`"))
        #expect(featuresDoc.contains("hot-resizes the cached engine"))
        #expect(!runtimeDoc.contains("Defaults to `4`"))
        #expect(!featuresDoc.contains("default `4`"))
        #expect(adapter.contains("hot-resized BatchEngine"))
        #expect(adapter.contains("rejected updateMaxBatchSize"))
    }

    @Test("MiMo and N2 tool preflight does not walk external bundles")
    func mimoAndN2ToolPreflightAvoidsExternalBundleWalk() throws {
        let service = try Self.source("Services/Inference/MLXService.swift")
        let support = try #require(service.range(of: "nonisolated static func supportsLocalToolCalling"))
        let end =
            service.range(
                of: "private nonisolated static func localModelDirectory",
                range: support.lowerBound ..< service.endIndex
            )
            .map(\.lowerBound) ?? service.endIndex
        let body = String(service[support.lowerBound ..< end])
        let jangFastPath = try #require(body.range(of: "isKnownTextOnlyJANGRuntimeFamily"))
        let bundleLookup = try #require(body.range(of: "localModelDirectory(modelId: modelId)"))

        #expect(body.contains("if isKnownTextOnlyJANGRuntimeFamily(modelId: modelId)"))
        #expect(body.contains("return true"))
        #expect(
            jangFastPath.lowerBound < bundleLookup.lowerBound,
            "MiMo/N2 JANG tool preflight must short-circuit before external bundle metadata lookup."
        )
    }

    @Test("Gemma text tool preflight avoids media bundle reads")
    func gemmaTextToolPreflightAvoidsMediaBundleReads() throws {
        let service = try Self.source("Services/Inference/MLXService.swift")
        let validate = try #require(service.range(of: "static func validateRuntimePolicy"))
        let support = try #require(service.range(of: "nonisolated static func supportsLocalToolCalling"))

        let validateEnd =
            service.range(
                of: "nonisolated static func supportsLocalToolCalling",
                range: validate.lowerBound ..< service.endIndex
            )
            .map(\.lowerBound) ?? service.endIndex
        let validateBody = String(service[validate.lowerBound ..< validateEnd])
        #expect(
            validateBody.contains("let mediaModalities: Set<ModelRuntimeRequestModality> = [.vision, .video, .audio]")
        )
        #expect(validateBody.contains("if !modalities.isDisjoint(with: mediaModalities)"))

        let supportEnd =
            service.range(
                of: "private nonisolated static func localModelDirectory",
                range: support.lowerBound ..< service.endIndex
            )
            .map(\.lowerBound) ?? service.endIndex
        let supportBody = String(service[support.lowerBound ..< supportEnd])
        let gemmaFastPath = try #require(supportBody.range(of: "ModelFamilyNames.isGemmaFamily"))
        let bundleLookup = try #require(supportBody.range(of: "localModelDirectory(modelId: modelId)"))
        #expect(
            gemmaFastPath.lowerBound < bundleLookup.lowerBound,
            "Gemma tool preflight must not synchronously read external bundle metadata."
        )
    }

    @Test("Runtime docs keep upstream Metal fault boundaries explicit")
    func inferenceDocsKeepUpstreamMetalFaultBoundaries() throws {
        let runtimeDoc = try Self.source("../../docs/INFERENCE_RUNTIME.md")
        let lingDoc = try Self.source("../../docs/LING_JANGTQ2_LONG_PROMPT_CRASH.md")

        #expect(runtimeDoc.contains("BailingLinearAttention.recurrentGLA"))
        #expect(runtimeDoc.contains("enableSSMReDerive=true"))
        #expect(runtimeDoc.contains("convertToBFloat16(model:)"))
        #expect(runtimeDoc.contains("mlx::core::Fence::wait"))
        #expect(runtimeDoc.contains("AGX::ComputeContext::endComputePass"))
        #expect(lingDoc.contains("EXC_BAD_ACCESS"))
        #expect(lingDoc.contains("BatchEngine.stepPrefill"))
    }

    @Test("No Automatic Limits clears stale physical load cap from both controls")
    func noAutomaticLimitsClearsStalePhysicalLoadCap() throws {
        let source = try Self.source("Views/Settings/ServerSettings/MemorySafetySection.swift")

        #expect(source.contains("SettingsMenuPicker(selection: memorySafetyModeBinding)"))
        #expect(source.contains("if level == 4"))
        #expect(source.contains("if newMode == .diagnosticDangerous"))
        #expect(
            source.components(separatedBy: "draft.memorySafety.customPhysicalMemoryFraction = nil")
                .count == 3,
            "Both the slider and mode picker must clear the stale custom fraction."
        )
    }

    @Test("SwiftUI previews are gated out of CLI SwiftPM builds")
    func swiftUIPreviewsArePreviewMacroGated() throws {
        var failures: [String] = []

        for url in try Self.swiftFiles(under: "Views") {
            let source = try String(contentsOf: url, encoding: .utf8)
            let lines = source.components(separatedBy: .newlines)
            let previewLines = lines.indices.filter { lines[$0].hasPrefix("#Preview") }
            guard let firstPreviewLine = previewLines.first,
                let lastPreviewLine = previewLines.last
            else {
                continue
            }

            let relativePath = url.path.replacingOccurrences(
                of: Self.packageRoot().path + "/",
                with: ""
            )

            let guardLine = firstPreviewLine > 0 ? lines[firstPreviewLine - 1] : ""
            if guardLine != "#if DEBUG && canImport(PreviewsMacros)" {
                failures.append("\(relativePath): first #Preview is not preceded by the PreviewsMacros gate")
                continue
            }

            var braceDepth = 0
            var sawOpeningBrace = false
            var previewCloseLine: Int?
            for index in lastPreviewLine ..< lines.count {
                for character in lines[index] {
                    switch character {
                    case "{":
                        braceDepth += 1
                        sawOpeningBrace = true
                    case "}":
                        if sawOpeningBrace {
                            braceDepth -= 1
                        }
                    default:
                        break
                    }
                }

                if sawOpeningBrace, braceDepth == 0 {
                    previewCloseLine = index
                    break
                }
            }

            guard let previewCloseLine else {
                failures.append("\(relativePath): last #Preview block did not close")
                continue
            }

            let searchStart = previewCloseLine + 1
            let nextContentLine =
                searchStart < lines.endIndex
                ? lines.indices[searchStart...]
                    .first { !lines[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                : nil
            if nextContentLine == nil || lines[nextContentLine!] != "#endif" {
                failures.append(
                    "\(relativePath): PreviewsMacros gate must close immediately after the last preview block"
                )
            }
        }

        if !failures.isEmpty {
            let message = failures.joined(separator: "\n")
            Issue.record("\(message)")
        }
    }

    @Test("Sentry inference breadcrumbs expose token count without prompt-content filtering")
    func sentryInferenceBreadcrumbsExposeTokenCountWithoutPromptFilter() throws {
        let adapter = try Self.source("Services/ModelRuntime/MLXBatchAdapter.swift")
        let crashReporting = try Self.source("Services/CrashReportingService.swift")

        #expect(
            crashReporting.contains("guard SentrySDK.isEnabled else { return }"),
            "Breadcrumb recording must no-op before Sentry starts; otherwise keychain-free/dev runs log SDK-disabled breadcrumb errors."
        )
        #expect(adapter.contains("input_tokens=\\(prepared.promptTokens.count)"))
        #expect(
            !adapter.contains("message: \"begin model=\\(modelName) promptTokens="),
            "Sentry scrubs breadcrumbs containing prompt-like fields as content; token counts must remain visible for OOM/context-growth triage"
        )
        #expect(adapter.contains("submit model=\\(modelName) batch=\\(maxBatchSize)"))
    }

    /// Pins the release-observability wiring added after the 0.22.6 triage,
    /// which had no structured Logs rows, no usable users-affected counts, and
    /// no commit/deploy association to attribute regressions against.
    @Test("Sentry release telemetry keeps sessions, logs, and the anonymous install id")
    func sentryReleaseTelemetryWiring() throws {
        let crashReporting = try Self.source("Services/CrashReportingService.swift")

        // Release health sessions and structured logs must stay enabled.
        #expect(crashReporting.contains("options.enableAutoSessionTracking = true"))
        #expect(crashReporting.contains("options.enableLogs = true"))

        // Breadcrumbs mirror into Sentry Logs so releases have a queryable
        // timeline even when few events are captured.
        #expect(crashReporting.contains("SentrySDK.logger.info(message, attributes: [\"category\": category])"))

        // beforeSend must keep ONLY the SDK's anonymous installation id —
        // blanking the whole user (`event.user = nil`, as 0.22.6 shipped)
        // makes every issue report "Users Impacted: 0"; attaching anything
        // more would break the "nothing is tied to you" consent promise.
        #expect(crashReporting.contains("anonymous.userId = event.user?.userId"))
        #expect(!crashReporting.contains("event.user = nil"))
        #expect(crashReporting.contains("event.serverName = nil"))
        #expect(crashReporting.contains("options.sendDefaultPii = false"))
    }

    @Test("manual MTP block stays visible and truthful in the model picker")
    func manualMTPBlockPickerWiring() throws {
        let picker = try Self.source("Views/Chat/FloatingInputCard.swift")

        #expect(picker.contains("nativeMTPManuallyBlockedModels"))
        #expect(picker.contains("manual=blocked"))
        #expect(
            picker.contains(
                "nativeMTPManuallyBlockedModels.contains(identity) ? \"off\" : shown"
            ),
            "A globally saved Adaptive request must render as Off for a bundle whose runtime blocks native MTP."
        )
        #expect(
            picker.contains("? [ModelOptionSegment(id: \"off\", label: L(\"Off (AR)\"))]"),
            "Blocked bundles must not advertise selectable Adaptive chips."
        )
    }

    @Test("SSD capacity provider is installed once and reads the background cache")
    func diskCapacityProviderWiring() throws {
        let app = try Self.source("AppDelegate.swift")
        let bridge = try Self.source("Utils/VolumeAvailableCapacityCache+DiskCache.swift")
        let invocation = "VolumeAvailableCapacityCache.installAsDiskCacheFreeSpaceProvider()"
        #expect(app.components(separatedBy: invocation).count == 2,
                "The runtime must receive the shared capacity provider exactly once at launch")
        let recovery = try #require(app.range(of: "MLXErrorRecovery.installGlobalHandler()"))
        let provider = try #require(app.range(of: invocation))
        #expect(recovery.upperBound < provider.lowerBound)
        #expect(bridge.contains("DiskCacheVolumeSnapshot.setPurgeableInclusiveFreeBytesProvider"))
        #expect(bridge.contains("shared.cachedBytes(forPath: path)"))
        #expect(!bridge.contains("volumeAvailableCapacityForImportantUsageKey"),
                "The runtime callback must not issue the blocking volume query")
    }

}
