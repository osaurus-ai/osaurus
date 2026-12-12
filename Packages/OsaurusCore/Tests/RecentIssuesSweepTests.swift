//
//  RecentIssuesSweepTests.swift
//  osaurusTests
//
//  Regression coverage for recent GitHub issue fixes:
//   - #3587: DeepSeek-V4.1 Engram preflight validation
//   - #3734: Template/bundle re-import preserves user Action Bar starters
//   - #3717: Agent "Delete Data" reports memory DB failures instead of faking success
//   - #3685: Loopback custom providers remain reachable while offline
//   - #3684: ShellSandboxProfile Xcode xcconfig & nested-sandbox toolchain hints
//   - #3522: Bounded host-folder shadows, enable toggle, and retention/clear cleanup
//   - #3526: Per-agent context window cap draft/advisory & >65k subagent token bounds
//

import Foundation
import Testing

@testable import OsaurusCore

struct RecentIssuesSweepTests {

    // MARK: - #3587: Engram preflight

    @Test func engramPreflightPassesWhenCompleteAndFailsActionablyWhenMissing() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("engram-preflight-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let config: [String: Any] = [
            "model_type": "deepseek_v41",
            "text_config": [
                "engram_layer_ids": [1, 14]
            ],
        ]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: root.appendingPathComponent("config.json"))

        // Missing both aux and engram/ directory.
        do {
            try ModelRuntime.validateEngramAssetsIfRequired(at: root, name: "DeepSeek-V4.1-Flash")
            Issue.record("Expected missing Engram assets error")
        } catch let error as NSError {
            #expect(error.domain == "ModelRuntime")
            #expect(error.code == 6)
            #expect(error.localizedDescription.contains("engram_aux.safetensors"))
            #expect(error.localizedDescription.contains("engram/"))
            #expect(error.localizedDescription.contains("Repair"))
        }

        // Create engram/ with shard but no aux -> code 5 (auto-fetchable aux).
        let engramDir = root.appendingPathComponent("engram", isDirectory: true)
        try fm.createDirectory(at: engramDir, withIntermediateDirectories: true)
        try Data([0]).write(to: engramDir.appendingPathComponent("model-00047-of-00048.safetensors"))

        do {
            try ModelRuntime.validateEngramAssetsIfRequired(at: root, name: "DeepSeek-V4.1-Flash")
            Issue.record("Expected missing engram_aux.safetensors error")
        } catch let error as NSError {
            #expect(error.code == 5)
            #expect(error.localizedDescription.contains("engram_aux.safetensors"))
        }

        // Add aux -> passes.
        try Data([0]).write(to: root.appendingPathComponent("engram_aux.safetensors"))
        try ModelRuntime.validateEngramAssetsIfRequired(at: root, name: "DeepSeek-V4.1-Flash")

        // Index referencing missing shard -> fails naming the missing shard.
        let index: [String: Any] = [
            "weight_map": [
                "layers.1.engram.embed.weight": "model-00047-of-00048.safetensors",
                "layers.14.engram.embed.weight": "model-00048-of-00048.safetensors",
            ]
        ]
        try JSONSerialization.data(withJSONObject: index)
            .write(to: engramDir.appendingPathComponent("engram.safetensors.index.json"))

        do {
            try ModelRuntime.validateEngramAssetsIfRequired(at: root, name: "DeepSeek-V4.1-Flash")
            Issue.record("Expected missing indexed Engram shard error")
        } catch let error as NSError {
            #expect(error.code == 6)
            #expect(error.localizedDescription.contains("model-00048-of-00048.safetensors"))
        }
    }

    // MARK: - #3734: Action Bar merge on re-import

    @Test func templateReimportPreservesUserStartersAndReplacesOwnTemplateStarters() throws {
        // Legacy JSON without `source` decodes as user-owned (`source == nil`).
        let legacyJSON = #"[{"id":"00000000-0000-4000-8000-000000000010","icon":"star","text":"My starter","prompt":"Help me with X"}]"#
        let decoded = try JSONDecoder().decode([AgentQuickAction].self, from: Data(legacyJSON.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].source == nil)

        let userAction = decoded[0]
        let oldTemplateAction = AgentQuickAction(
            icon: "doc.text", text: "Old template", prompt: "Old prompt", source: "bundle.alpha"
        )
        let otherBundleAction = AgentQuickAction(
            icon: "bolt", text: "Other bundle", prompt: "Other prompt", source: "bundle.beta"
        )

        let incoming = [
            AgentQuickAction(icon: "sparkles", text: "my starter", prompt: "help me with x"), // duplicates user
            AgentQuickAction(icon: "wand.and.stars", text: "New template", prompt: "New prompt"),
        ]

        let merged = AgentQuickAction.mergingImported(
            incoming,
            from: "bundle.alpha",
            into: [userAction, oldTemplateAction, otherBundleAction]
        )

        #expect(merged.count == 3)
        #expect(merged[0].id == userAction.id)
        #expect(merged[0].source == nil)
        #expect(merged[1].id == otherBundleAction.id)
        #expect(merged[1].source == "bundle.beta")
        #expect(merged[2].text == "New template")
        #expect(merged[2].source == "bundle.alpha")
    }

    // MARK: - #3717: Agent data wipe error handling

    @Test func agentDataWiperReportsFailuresAndGuardsVectorCleanup() {
        enum FakeDBError: LocalizedError {
            case locked
            var errorDescription: String? { "database is locked" }
        }

        // Open failure: nothing succeeds, vector cleanup stays `.none`.
        let openFailed = AgentDataWiper.wipeMemory(
            agentScope: "agent-1",
            wipeFacts: true,
            wipeEpisodes: true,
            wipeChats: true,
            isOpen: { false },
            open: { throw FakeDBError.locked },
            deletePinnedFacts: { _ in },
            deleteEpisodes: { _ in },
            deleteConversationMemory: { _ in }
        )
        #expect(!openFailed.allSucceeded)
        #expect(openFailed.failures.count == 3)
        #expect(openFailed.failureSummary.contains("database is locked"))
        #expect(openFailed.vectorCleanup(requestedChats: true, requestedFacts: true, requestedEpisodes: true) == .none)

        // Partial failure: pinned facts fail while episodes & chats succeed -> never full index delete.
        let partial = AgentDataWiper.wipeMemory(
            agentScope: "agent-1",
            wipeFacts: true,
            wipeEpisodes: true,
            wipeChats: true,
            isOpen: { true },
            open: {},
            deletePinnedFacts: { _ in throw FakeDBError.locked },
            deleteEpisodes: { _ in },
            deleteConversationMemory: { _ in }
        )
        #expect(!partial.allSucceeded)
        #expect(partial.failures[.pinnedFacts] == "database is locked")
        #expect(partial.deletedEpisodes)
        #expect(partial.deletedConversationMemory)
        #expect(
            partial.vectorCleanup(requestedChats: true, requestedFacts: true, requestedEpisodes: true)
                == .evictAgent
        )

        // Full success: deletes vector index.
        let full = AgentDataWiper.wipeMemory(
            agentScope: "agent-1",
            wipeFacts: true,
            wipeEpisodes: true,
            wipeChats: true,
            isOpen: { true },
            open: {},
            deletePinnedFacts: { _ in },
            deleteEpisodes: { _ in },
            deleteConversationMemory: { _ in }
        )
        #expect(full.allSucceeded)
        #expect(
            full.vectorCleanup(requestedChats: true, requestedFacts: true, requestedEpisodes: true)
                == .deleteAgentIndex
        )
    }

    // MARK: - #3685: Loopback providers offline

    @Test func loopbackHostDetectionCoversIPv4IPv6AndLocalhostVariants() {
        let loopback = [
            "localhost",
            "LOCALHOST",
            "localhost.",
            "ollama.localhost",
            "localhost:11434",
            "localhost:11434/v1",
            "127.0.0.1",
            "127.0.0.1:8080",
            "127.0.0.2",
            "127.255.255.254",
            "::1",
            "[::1]",
            "[::1]:8080",
            "0:0:0:0:0:0:0:1",
            "::ffff:127.0.0.1",
            "[::ffff:127.0.0.1]:11434",
        ]
        for host in loopback {
            #expect(RemoteProvider.isLoopbackHost(host), "Expected loopback for \(host)")
        }

        let external = [
            "",
            "api.openai.com",
            "localhost.evil.com",
            "128.0.0.1",
            "192.168.1.5",
            "10.0.0.1",
            "2001:db8::1",
            "[2001:db8::1]:443",
        ]
        for host in external {
            #expect(!RemoteProvider.isLoopbackHost(host), "Expected non-loopback for \(host)")
        }
    }

    @MainActor
    @Test func offlineModeHidesCloudProvidersWhileKeepingLoopbackProvidersReachable() async throws {
        try await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let local = RemoteProvider(
                name: "Local Ollama Test",
                host: "127.0.0.1",
                providerProtocol: .http,
                port: 11434,
                autoConnect: false
            )
            let cloud = RemoteProvider(
                name: "Cloud OpenAI Test",
                host: "api.openai.com",
                providerProtocol: .https,
                autoConnect: false
            )

            manager.addProvider(local, apiKey: nil, isEphemeral: true)
            manager.addProvider(cloud, apiKey: nil, isEphemeral: true)
            let prevFetchOverride = manager.testFetchModelsOverride
            manager.testFetchModelsOverride = { provider in
                if provider.id == local.id { return ["qwen3:8b"] }
                if provider.id == cloud.id { return ["gpt-5"] }
                return []
            }
            defer {
                manager.testFetchModelsOverride = prevFetchOverride
                manager.handleNetworkPathUpdate(satisfied: true)
                manager._testRemoveProviders(ids: [local.id, cloud.id])
            }

            try await manager.connect(providerId: local.id)
            try await manager.connect(providerId: cloud.id)

            // Online: both providers exposed.
            manager.handleNetworkPathUpdate(satisfied: true)
            #expect(manager.cachedAvailableModels().contains { $0.providerId == local.id })
            #expect(manager.cachedAvailableModels().contains { $0.providerId == cloud.id })
            #expect(manager.connectedSpawnModelTargets().contains { $0.providerId == local.id })
            #expect(manager.connectedSpawnModelTargets().contains { $0.providerId == cloud.id })

            // Offline: only loopback provider remains exposed and dispatchable.
            manager.handleNetworkPathUpdate(satisfied: false)
            let offlineModels = manager.cachedAvailableModels()
            #expect(offlineModels.contains { $0.providerId == local.id })
            #expect(!offlineModels.contains { $0.providerId == cloud.id })
            var offlineServiceIds: Set<UUID> = []
            for svc in manager.connectedServices() {
                offlineServiceIds.insert(await svc.provider.id)
            }
            #expect(offlineServiceIds.contains(local.id))
            #expect(!offlineServiceIds.contains(cloud.id))
            #expect(manager.connectedSpawnModelTargets().contains { $0.providerId == local.id })
            #expect(!manager.connectedSpawnModelTargets().contains { $0.providerId == cloud.id })
            let index = manager.connectedSpawnModelTargetIndex()
            #expect(index.target(forStoredId: "local-ollama-test/qwen3:8b")?.providerId == local.id)
            #expect(index.target(forStoredId: "cloud-openai-test/gpt-5") == nil)
            #expect(await manager.awaitService(forModel: "local-ollama-test/qwen3:8b", limit: 0.1) == nil)
            let cloudReason = await manager.awaitService(forModel: "cloud-openai-test/gpt-5", limit: 0.1)
            #expect(cloudReason?.reason == .offline)

            // Recovery edge: cloud provider returns.
            manager.handleNetworkPathUpdate(satisfied: true)
            #expect(manager.cachedAvailableModels().contains { $0.providerId == local.id })
            #expect(manager.cachedAvailableModels().contains { $0.providerId == cloud.id })
        }
    }

    // MARK: - #3684: ShellSandboxProfile Xcode config & hints

    @Test func xcodeSandboxConfigAndNestedSandboxHintsWork() throws {
        let xcconfigPath = try #require(ShellSandboxProfile.ensureXcodeSandboxConfigFile())
        let contents = try String(contentsOfFile: xcconfigPath, encoding: .utf8)
        #expect(contents.contains("OTHER_SWIFT_FLAGS = $(inherited) -disable-sandbox"))
        #expect(contents.contains("ENABLE_USER_SCRIPT_SANDBOXING = NO"))
        #expect(contents.contains("CLANG_MODULE_CACHE_PATH = "))

        let xcodeHint = nestedSandboxToolchainHint(
            command: "xcodebuild -scheme MyApp build",
            exitCode: 65,
            stdout: "",
            stderr: "sandbox-exec: sandbox_apply: Operation not permitted\n'swift-plugin-server' produced malformed response"
        )
        #expect(xcodeHint?.contains("-disable-sandbox") == true)
        #expect(xcodeHint?.contains("ENABLE_USER_SCRIPT_SANDBOXING=NO") == true)

        let swiftHint = nestedSandboxToolchainHint(
            command: "swift test",
            exitCode: 1,
            stdout: "",
            stderr: "sandbox-exec: sandbox_apply: Operation not permitted"
        )
        #expect(swiftHint?.contains("--disable-sandbox -Xswiftc -disable-sandbox") == true)

        let derivedDataHint = nestedSandboxToolchainHint(
            command: "xcodebuild -project App.xcodeproj -target App build",
            exitCode: 65,
            stdout: "",
            stderr: "Failed to create workspace arena at '/Users/me/Library/Developer/Xcode/DerivedData/App': Operation not permitted"
        )
        #expect(derivedDataHint?.contains("-derivedDataPath") == true)
    }

    // MARK: - #3522: FileHistory host shadow cap, toggle & clear

    @Test func fileHistorySkipsOversizedHostShadowAndSupportsDisableAndClear() async throws {
        let fm = FileManager.default
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let hostDir = env.tmp.appendingPathComponent("host", isDirectory: true)
        try fm.createDirectory(at: hostDir, withIntermediateDirectories: true)

        // Put a 4 KiB file in the host folder; set hostShadowByteLimit to 1 KiB.
        let bigFile = hostDir.appendingPathComponent("big.bin")
        try Data(repeating: 0xAB, count: 4096).write(to: bigFile)
        let noteFile = hostDir.appendingPathComponent("note.txt")
        try Data("before".utf8).write(to: noteFile)

        let journal = FileChangeJournal(
            database: env.db,
            storeRoot: env.storeRoot,
            hostRootProvider: { _, _ in hostDir },
            hostShadowByteLimit: 1024
        )

        // Opaque capture with fallback target: shadow must NOT be created, fallback precise snapshot captures note.txt.
        let token = await journal.beginCapture(
            sessionId: "s1",
            toolName: "shell_run",
            targets: [.init(kind: .hostFolder, rootId: hostDir.path, declaredPaths: nil, fallbackPaths: ["note.txt"])]
        )
        #expect(token.isFullyTracked)
        let shadowsDir = env.storeRoot.appendingPathComponent("shadows")
        let shadowEntries = (try? fm.contentsOfDirectory(atPath: shadowsDir.path)) ?? []
        #expect(shadowEntries.isEmpty, "Oversized host folder must never be cloned into shadows/")

        try Data("after".utf8).write(to: noteFile)
        let set = await journal.endCapture(token)
        #expect(set?.entries.count == 1)
        #expect(set?.entries.first?.pathKey.path == "note.txt")

        // Disabled journal skips capture completely.
        let disabledJournal = FileChangeJournal(
            database: env.db,
            storeRoot: env.storeRoot,
            hostRootProvider: { _, _ in hostDir },
            isEnabledProvider: { false }
        )
        let disabledToken = await disabledJournal.beginCapture(
            sessionId: "s2",
            toolName: "file_write",
            targets: [.init(kind: .hostFolder, rootId: hostDir.path, declaredPaths: ["note.txt"])]
        )
        try Data("after-disabled".utf8).write(to: noteFile)
        let disabledSet = await disabledJournal.endCapture(disabledToken)
        #expect(disabledSet == nil)

        // Legacy retention decoding defaults `enabled` to true.
        let legacyRetention = try JSONDecoder().decode(FileHistoryRetention.self, from: Data("{}".utf8))
        #expect(legacyRetention.enabled == true)

        // Clear all history removes objects and unused shadows.
        let cleared = await journal.clearAllHistory()
        #expect(cleared >= 1)
        #expect(await journal.storedBytes() == 0)
    }

    // MARK: - #3526: Per-agent context window cap & >65k subagent token bounds

    @Test func contextWindowCapDraftAndAdvisoryAndSubagentBounds() throws {
        var draft = AgentGenerationDraft(settings: AgentGenerationSettings(contextLengthCap: 131_072))
        #expect(draft.contextLengthCap.isCustom)
        #expect(draft.contextLengthCap.text == "131072")
        #expect(draft.overrideCount == 1)

        let values = try draft.validated()
        #expect(values.settings?.contextLengthCap == 131_072)

        draft.contextLengthCap.text = "0"
        #expect(draft.validationMessage(for: .contextLengthCap) != nil)

        draft.contextLengthCap.setCustom(false)
        #expect(try draft.validated().settings == nil)

        // Advisory warns when local request exceeds RAM-safe KV retention cap (e.g. 65,536).
        let kvWarning = AgentGenerationSettingsEditor.contextWindowAdvisory(
            requestedCap: 131_072,
            resolvedKVCap: 65_536,
            modelContextLength: 262_144,
            isLocal: true
        )
        #expect(kvWarning?.contains("65,536") == true)
        #expect(kvWarning?.contains("KV Retention Override") == true)

        // Advisory warns when exceeding native model window.
        let nativeWarning = AgentGenerationSettingsEditor.contextWindowAdvisory(
            requestedCap: 300_000,
            resolvedKVCap: nil,
            modelContextLength: 262_144,
            isLocal: true
        )
        #expect(nativeWarning?.contains("262,144") == true)

        // Within limits -> no warning.
        #expect(
            AgentGenerationSettingsEditor.contextWindowAdvisory(
                requestedCap: 32_768,
                resolvedKVCap: 65_536,
                modelContextLength: 262_144,
                isLocal: true
            ) == nil
        )

        // Subagent token bounds allow >65k.
        #expect(SubagentBudgets.tokenBounds.contains(131_072))
        #expect(SubagentBudgets.tokenBounds.contains(262_144))
    }
}
