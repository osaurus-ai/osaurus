//
//  HTTPHandlerEndpointTests.swift
//  OsaurusCoreTests
//
//  Handler-level coverage relocated from the (now-deleted) `Router.swift`
//  unit tests. The legacy `Router` was a dead reference dispatcher; the
//  production HTTP path is fully owned by `HTTPHandler`. These tests boot a
//  real NIO server (loopback-trusted, so the protected routes pass the auth
//  gate without a token) and assert the same endpoint behavior the old
//  `router_*` tests covered: `/health`, `/`, `/models`, `/v1/models`, and a
//  404 for an unknown path.
//

import Foundation
@preconcurrency import MLXLMCommon
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct HTTPHandlerEndpointTests {

    @Test(arguments: ["/v1/embeddings", "/embeddings", "/api/embed", "/embed"])
    func embeddings_rejectUnsupportedModelBeforeLoading(_ path: String) async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }
        for model in ["mxbai-embed-large-v1", "bge-small-en-v1.5", "other/potion-base-4M", "bad\"model\\\n"] {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "input": "test"])
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["data"] == nil)
            #expect(object["embeddings"] == nil)
            let message: String
            if path.hasSuffix("embeddings") {
                let error = try #require(object["error"] as? [String: Any])
                #expect(error["code"] as? String == "unsupported_embedding_model")
                #expect(error["param"] as? String == "model")
                message = try #require(error["message"] as? String)
            } else {
                message = try #require(object["error"] as? String)
            }
            #expect(message.contains(model))
        }
    }

    @Test func schemaNumbersRejectedBeforeDTORoundingAndSSE() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }
        for responses in [false, true] {
            for number in ["9007199254740993", "1.0000000000000001", "9.007199254740993e15"] {
                let suffix = "{\"const\":" + number + "}"
                let body = responses
                    ? "{\"model\":\"fake\",\"input\":\"test\",\"stream\":true,\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":\"n\",\"schema\":" + suffix + "}}}"
                    : "{\"model\":\"fake\",\"messages\":[],\"stream\":true,\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"n\",\"schema\":" + suffix + "}}}"
                let path = responses ? "/v1/responses" : "/v1/chat/completions"
                var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data(body.utf8)
                let (data, response) = try await URLSession.shared.data(for: request)
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == 400)
                #expect(http.value(forHTTPHeaderField: "Content-Type")?.contains("application/json") == true)
                #expect(String(decoding: data, as: UTF8.self).contains("Unsupported JSON schema"))
                #expect(!String(decoding: data, as: UTF8.self).contains("data: "))
            }
        }
    }

    @Test func responsesInvalidSchemaFailsBeforeStreamingHead() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }
        let formats: [[String: Any]] = [
            ["type": "json_schema"],
            ["type": "json_schema", "name": "bad", "schema": ["type": "string", "pattern": "[a-z]+"]],
            ["type": "unknown_format"],
        ]
        for format in formats {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/v1/responses")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": "fake", "input": "answer", "stream": true, "text": ["format": format],
            ])
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 400)
            #expect(http.value(forHTTPHeaderField: "Content-Type")?.contains("application/json") == true)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let error = try #require(body["error"] as? [String: Any])
            #expect(error["code"] as? String == "invalid_request_error")
            #expect(!String(decoding: data, as: UTF8.self).contains("data: "))
        }
    }

    @Test func health_endpoint_returns_healthy_json() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/health")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["status"] as? String == "healthy")
    }

    @Test func root_endpoint_returns_banner() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("Osaurus Server is running"))
    }

    @Test func models_endpoint_returns_list() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/models")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let modelsResponse = try JSONDecoder().decode(ModelsResponse.self, from: data)
        #expect(modelsResponse.object == "list")
        #expect(modelsResponse.data.count >= 0)

        // OpenAI-compatible alias.
        let (_, resp2) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)
    }

    /// Issue #2629: Ollama clients take a name from /api/tags and pass it
    /// straight to /api/show. External (HF cache) models are listed by bare
    /// repo name, which /api/show used to 404 on.
    @Test func apiShow_resolvesExternalModelNameListedByApiTags() async throws {
        try await OsaurusTestGlobals.withPathsLock {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(
                "osaurus-api-show-external-\(UUID().uuidString)",
                isDirectory: true
            )
            let previousRoot = OsaurusPaths.overrideRoot
            let previousExternal = ExternalModelLocator.testRootsOverride
            let previousLocal = ModelManager.scanLocalModelsOverrideForTests
            let previousWait = ModelManager.localModelsScanWaitLimitOverrideForTests
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                ExternalModelLocator.testRootsOverride = previousExternal
                ModelManager.scanLocalModelsOverrideForTests = previousLocal
                ModelManager.localModelsScanWaitLimitOverrideForTests = previousWait
                ExternalModelLocator.invalidateInMemory()
                ModelManager.invalidateLocalModelsCache()
                NotificationCenter.default.post(name: .localModelsChanged, object: nil)
                try? fm.removeItem(at: root)
            }
            OsaurusPaths.overrideRoot = root.appendingPathComponent("state", isDirectory: true)
            // Keep /api/tags off the developer's real models folder and bound
            // its local-scan wait; external models come from the locator's
            // own snapshot either way.
            ModelManager.scanLocalModelsOverrideForTests = { _ in [] }
            ModelManager.localModelsScanWaitLimitOverrideForTests = 1
            ModelManager.invalidateLocalModelsCache()

            let repo = "Show-E2E-\(UUID().uuidString.prefix(8).lowercased())"
            let hfRoot = root.appendingPathComponent("hf", isDirectory: true)
            let modelDir = hfRoot.appendingPathComponent("models--org--\(repo)", isDirectory: true)
            let refsDir = modelDir.appendingPathComponent("refs", isDirectory: true)
            let snapshot = modelDir.appendingPathComponent("snapshots/abc123", isDirectory: true)
            try fm.createDirectory(at: refsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Data("abc123".utf8).write(to: refsDir.appendingPathComponent("main"))
            try Data(#"{"model_type":"qwen3","max_position_embeddings":4096}"#.utf8)
                .write(to: snapshot.appendingPathComponent("config.json"))
            try Data("{}".utf8).write(to: snapshot.appendingPathComponent("tokenizer.json"))
            try Data("w".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
            ExternalModelLocator.testRootsOverride = [(root: hfRoot, source: .huggingFaceCache)]
            ExternalModelLocator.invalidateInMemory()
            ExternalModelLocator.rescan()

            let server = try await startServer()
            defer { Task { await server.shutdown() } }
            let base = "http://\(server.host):\(server.port)"

            let (tagsData, tagsResp) = try await URLSession.shared.data(from: URL(string: "\(base)/api/tags")!)
            #expect((tagsResp as? HTTPURLResponse)?.statusCode == 200)
            let tags = try JSONSerialization.jsonObject(with: tagsData) as? [String: Any]
            let names = (tags?["models"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            let listed = try #require(names.first { $0.caseInsensitiveCompare(repo) == .orderedSame })

            var show = URLRequest(url: URL(string: "\(base)/api/show")!)
            show.httpMethod = "POST"
            show.setValue("application/json", forHTTPHeaderField: "Content-Type")
            show.httpBody = try JSONSerialization.data(withJSONObject: ["model": listed])
            let (showData, showResp) = try await URLSession.shared.data(for: show)
            #expect((showResp as? HTTPURLResponse)?.statusCode == 200)
            let body = try JSONSerialization.jsonObject(with: showData) as? [String: Any]
            let modelInfo = body?["model_info"] as? [String: Any]
            #expect(modelInfo?["general.architecture"] as? String == "qwen3")
            #expect(modelInfo?["qwen3.context_length"] as? Int == 4096)
        }
    }

    @Test func unknown_path_returns_404() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/unknown")!)
        request.httpMethod = "POST"
        let (_, keyless) = try await URLSession.shared.data(for: request)
        #expect((keyless as? HTTPURLResponse)?.statusCode == 401, "an unlisted route is locked")
        request.presentOsaurusAppToken()
        let (_, resp) = try await URLSession.shared.data(for: request)
        #expect((resp as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test func runtimeSettings_get_returnsPersistedSnapshot() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            var settings = VMLXServerRuntimeSettings()
            settings.generation.temperature = 0.31
            ServerRuntimeSettingsStore.save(settings)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            let (data, resp) = try await URLSession.shared.dataAsOsaurusApp(
                from: URL(string: "http://\(server.host):\(server.port)/admin/runtime-settings")!
            )

            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let decoded = try JSONDecoder().decode(RuntimeSettingsResponse.self, from: data)
            #expect(decoded.status == "ok")
            #expect(decoded.settings.generation.temperature == 0.31)
        }
    }

    @Test func cacheStats_reportsEffectiveDSV4ActivationQATLoadValue() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            var settings = VMLXServerRuntimeSettings()
            settings.performance = VMLXServerPerformanceSettings(
                deepseekV4ActivationQAT: true)
            ServerRuntimeSettingsStore.save(settings)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            let (data, resp) = try await URLSession.shared.data(
                from: URL(
                    string: "http://\(server.host):\(server.port)/admin/cache-stats")!)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let object = try #require(
                JSONSerialization.jsonObject(with: data) as? [String: Any])
            let memorySafety = try #require(
                object["memory_safety"] as? [String: Any])
            let loadConfiguration = try #require(
                memorySafety["load_configuration"] as? [String: Any])

            #expect(loadConfiguration["deepseek_v4_activation_qat"] as? Bool == true)
        }
    }

    @Test func runtimeSettings_put_persistsAndReportsRuntimeEffects() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            let initial = VMLXServerRuntimeSettings()
            ServerRuntimeSettingsStore.save(initial)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            var next = initial
            next.generation.temperature = 0.42
            next.concurrency.maxConcurrentSequences = 2
            let (data, resp) = try await putRuntimeSettings(next, server: server)

            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let decoded = try JSONDecoder().decode(RuntimeSettingsResponse.self, from: data)
            #expect(decoded.settings.generation.temperature == 0.42)
            #expect(decoded.settings.concurrency.maxConcurrentSequences == 2)
            #expect(decoded.effects?.runtimeConfigInvalidated == true)
            #expect(decoded.effects?.loadedModelRefreshNeeded == false)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let persisted = ServerRuntimeSettingsStore.snapshot()
            #expect(persisted.generation.temperature == 0.42)
            #expect(persisted.concurrency.maxConcurrentSequences == 2)
        }
    }

    @Test @MainActor
    func runtimeSettings_put_mtpTransitionsMatchControllerDecisions() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            var previous = VMLXServerRuntimeSettings()
            previous.mtp = .init(mode: .forceOn, explicitDepth: 1)
            ServerRuntimeSettingsStore.save(previous)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            previous = ServerRuntimeSettingsStore.snapshot()
            #expect(previous.mtp == .init(mode: .auto))
            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            // Exercise the real endpoint, not a duplicate decision helper.
            // No model is resident: load effects here are policy receipts,
            // not evidence of a real container unload or head activation.
            let transitions: [(VMLXServerMTPSettings, Bool, Bool)] = [
                (.init(mode: .forceOn, explicitDepth: 3), false, false),
                (.init(mode: .auto), false, false),
                (.init(mode: .auto, draftTokenLimit: 2), false, false),
                (.init(mode: .auto, draftTokenLimit: 2), false, false),
                (.init(mode: .off), true, true),
                (.init(mode: .forceOn, explicitDepth: 1), true, true),
                (.init(mode: .off, draftTokenLimit: 2, explicitDepth: 3), true, true),
                (.init(mode: .off), false, false),
            ]
            for (mtp, refreshExpected, invalidateExpected) in transitions {
                var next = previous
                next.mtp = mtp
                let (data, response) = try await putRuntimeSettings(next, server: server)
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                let decoded = try JSONDecoder().decode(RuntimeSettingsResponse.self, from: data)
                // The endpoint must describe the effective saved policy, not
                // echo a legacy depth that persistence immediately migrates.
                next.mtp = .init(mode: mtp.mode == .off ? .off : .auto)
                ServerRuntimeSettingsStore.invalidateSnapshot()
                #expect(decoded.effects?.loadedModelRefreshNeeded == refreshExpected)
                #expect(decoded.effects?.runtimeConfigInvalidated == invalidateExpected)
                #expect(decoded.settings.mtp == next.mtp)
                #expect(ServerRuntimeSettingsStore.snapshot().mtp == next.mtp)
                #expect(
                    decoded.effects?.loadedModelRefreshNeeded
                        == ServerController.loadedModelRuntimeInputsRequireRefresh(previous: previous, next: next)
                )
                #expect(
                    decoded.effects?.runtimeConfigInvalidated
                        == ServerController.runtimeConfigInputsRequireInvalidate(previous: previous, next: next)
                )
                previous = ServerRuntimeSettingsStore.snapshot()
            }
        }
    }

    @Test @MainActor
    func runtimeSettings_put_clearPersistsNullAndResolvedCapacity()
        async throws
    {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            var initial = VMLXServerRuntimeSettings()
            initial.concurrency.maxConcurrentSequences = 8
            ServerRuntimeSettingsStore.save(initial)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            var automatic = initial
            automatic.concurrency.maxConcurrentSequences = nil
            let (data, resp) = try await putRuntimeSettings(
                automatic,
                server: server
            )

            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let decoded = try JSONDecoder().decode(
                RuntimeSettingsResponse.self,
                from: data
            )
            #expect(
                decoded.settings.concurrency.maxConcurrentSequences == nil
            )

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let persisted = ServerRuntimeSettingsStore.snapshot()
            #expect(
                persisted.concurrency.maxConcurrentSequences == nil
            )
            #expect(
                ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                    for: persisted
                ) == 1
            )
        }
    }

    @Test func runtimeSettings_put_performanceChange_refreshesLoadedModel() async throws {
        // Decode-performance levers (compiled decode + tied-head codec) are
        // applied at model LOAD, so toggling them must evict the resident model
        // — otherwise the UI toggle silently no-ops until a manual reload.
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            let initial = VMLXServerRuntimeSettings()
            ServerRuntimeSettingsStore.save(initial)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            // Tied-head change alone: live via reload, no restart required.
            var headOnly = initial
            headOnly.performance = VMLXServerPerformanceSettings(
                tiedHeadCodec: .q6,
                compiledDecode: false,
                deepseekV4ActivationQAT: false
            )
            let (headData, headResp) = try await putRuntimeSettings(headOnly, server: server)
            #expect((headResp as? HTTPURLResponse)?.statusCode == 200)
            let headDecoded = try JSONDecoder().decode(RuntimeSettingsResponse.self, from: headData)
            #expect(headDecoded.effects?.loadedModelRefreshNeeded == true)
            #expect(headDecoded.effects?.compiledDecodeRestartRequired == false)
            #expect(headDecoded.settings.effectivePerformance.tiedHeadCodec == .q6)

            // DSV4 activation QAT is another load-time graph choice. It must
            // unload the resident model but does not require an app restart.
            var qatOn = headOnly
            qatOn.performance = VMLXServerPerformanceSettings(
                tiedHeadCodec: .q6,
                compiledDecode: false,
                deepseekV4ActivationQAT: true
            )
            let (qatData, qatResp) = try await putRuntimeSettings(qatOn, server: server)
            #expect((qatResp as? HTTPURLResponse)?.statusCode == 200)
            let qatDecoded = try JSONDecoder().decode(
                RuntimeSettingsResponse.self, from: qatData)
            #expect(qatDecoded.effects?.loadedModelRefreshNeeded == true)
            #expect(qatDecoded.effects?.compiledDecodeRestartRequired == false)
            #expect(qatDecoded.settings.effectivePerformance.deepseekV4ActivationQAT == true)

            // Compiled-decode toggle: a process-startup lever, so the response
            // must report restart_required (it cannot engage mid-session).
            var next = qatOn
            next.performance = VMLXServerPerformanceSettings(
                tiedHeadCodec: .q6,
                compiledDecode: true,
                deepseekV4ActivationQAT: true
            )
            let (data, resp) = try await putRuntimeSettings(next, server: server)

            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let decoded = try JSONDecoder().decode(RuntimeSettingsResponse.self, from: data)
            #expect(decoded.effects?.loadedModelRefreshNeeded == true)
            #expect(decoded.effects?.compiledDecodeRestartRequired == true)
            #expect(decoded.settings.effectivePerformance.compiledDecode == true)
            #expect(decoded.settings.effectivePerformance.tiedHeadCodec == .q6)
            #expect(decoded.settings.effectivePerformance.deepseekV4ActivationQAT == true)
        }
    }

    @Test func runtimeSettings_put_rejectsNetworkRebindChanges() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            let initial = VMLXServerRuntimeSettings()
            ServerRuntimeSettingsStore.save(initial)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            var next = initial
            next.network.port = 4242
            let (_, resp) = try await putRuntimeSettings(next, server: server)

            #expect((resp as? HTTPURLResponse)?.statusCode == 400)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let persisted = ServerRuntimeSettingsStore.snapshot()
            #expect(persisted.network.port == initial.network.port)
        }
    }

    @Test func runtimeSettings_put_rejectsValidationErrors() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenRuntimeSettingsDirectory(dir) {
            let initial = VMLXServerRuntimeSettings()
            ServerRuntimeSettingsStore.save(initial)

            let server = try await startServer()
            defer { Task { await server.shutdown() } }

            var next = initial
            next.concurrency.maxConcurrentSequences = 0
            let (data, resp) = try await putRuntimeSettings(next, server: server)

            #expect((resp as? HTTPURLResponse)?.statusCode == 400)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let error = obj?["error"] as? [String: Any]
            #expect(error?["type"] as? String == "invalid_request_error")

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let persisted = ServerRuntimeSettingsStore.snapshot()
            #expect(persisted.concurrency.maxConcurrentSequences == initial.concurrency.maxConcurrentSequences)
        }
    }

    // MARK: - Agent metadata resolution

    /// A paired remote peer addresses agent metadata by the agent's crypto
    /// address (the stable identity it knows), not the host-local UUID. The
    /// host must resolve that address via `AgentIdentityRegistry` so model
    /// discovery returns the real metadata instead of `invalid_agent_id`
    /// (which degraded the remote model picker to `["default"]`).
    @Test func getAgent_byCryptoAddress_resolvesMetadata() async throws {
        // Storage lock before the server lease: the streaming suite takes
        // them in that order, and the reverse deadlocks the parallel run.
        try await ChatHistoryTestStorage.run {
            let server = try await startServer()
            defer { Task { await server.shutdown() } }
            let hostAgentId = UUID()
            let address = "0xfeed000000000000000000000000000000000099"
            let agent = Agent(
                id: hostAgentId,
                name: "Metadata Peer",
                defaultModel: "fake-metadata-model",
                isBuiltIn: false,
                agentIndex: 0,
                agentAddress: address,
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentManager.shared.add(agent)
            AgentIdentityRegistry.shared.update(
                addresses: [address],
                indices: [0],
                addressByAgentId: [hostAgentId: address]
            )
            defer {
                AgentIdentityRegistry.shared.update(addresses: [], indices: [], addressByAgentId: [:])
            }

            // Address resolves to this agent's metadata.
            let (data, resp) = try await URLSession.shared.dataAsOsaurusApp(
                from: URL(string: "http://\(server.host):\(server.port)/agents/\(address)")!
            )
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect(obj?["id"] as? String == hostAgentId.uuidString)
            #expect(obj?["default_model"] as? String == "fake-metadata-model")
            #expect(obj?["description"] as? String == "")
            // A blank description is not an error state.
            #expect(obj?["description_required"] == nil)
            #expect(obj?["description_validation"] == nil)
            let (listData, listResponse) = try await URLSession.shared.dataAsOsaurusApp(
                from: URL(string: "http://\(server.host):\(server.port)/agents")!)
            #expect((listResponse as? HTTPURLResponse)?.statusCode == 200)
            let list = try JSONSerialization.jsonObject(with: listData) as? [String: Any]
            let rows = list?["agents"] as? [[String: Any]]
            let listed = rows?.first { $0["id"] as? String == hostAgentId.uuidString }
            #expect(listed != nil)
            #expect(listed?["description_required"] == nil)


            // An address with no registry mapping still fails closed.
            let unknown = "0xdead000000000000000000000000000000000000"
            let (badData, badResp) = try await URLSession.shared.dataAsOsaurusApp(
                from: URL(string: "http://\(server.host):\(server.port)/agents/\(unknown)")!
            )
            #expect((badResp as? HTTPURLResponse)?.statusCode == 400)
            #expect(String(decoding: badData, as: UTF8.self).contains("invalid_agent_id"))

            _ = await AgentManager.shared.delete(id: hostAgentId)
        }
    }

    /// The agent's custom Action Bar (chat quick actions) is advertised on
    /// `GET /agents/{id}` so a connected peer can surface the agent's own
    /// prompt shortcuts, and the client parser round-trips it into metadata.
    @Test func getAgent_advertisesActionBarQuickActions() async throws {
        try await ChatHistoryTestStorage.run {
            let server = try await startServer()
            defer { Task { await server.shutdown() } }
            let hostAgentId = UUID()
            let address = "0xfeed0000000000000000000000000000000000aa"
            let actions = [
                AgentQuickAction(icon: "book", text: "Explain", prompt: "Explain "),
                AgentQuickAction(icon: "doc", text: "Summarize", prompt: "Summarize "),
            ]
            let agent = Agent(
                id: hostAgentId,
                name: "Action Bar Peer",
                description: "Explains and summarizes documents.",
                defaultModel: "fake-metadata-model",
                chatQuickActions: actions,
                isBuiltIn: false,
                agentIndex: 0,
                agentAddress: address,
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentManager.shared.add(agent)
            AgentIdentityRegistry.shared.update(
                addresses: [address],
                indices: [0],
                addressByAgentId: [hostAgentId: address]
            )
            defer {
                AgentIdentityRegistry.shared.update(addresses: [], indices: [], addressByAgentId: [:])
            }

            let (data, resp) = try await URLSession.shared.dataAsOsaurusApp(
                from: URL(string: "http://\(server.host):\(server.port)/agents/\(address)")!
            )
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect(obj?["description"] as? String == "Explains and summarizes documents.")
            #expect(obj?["description_required"] == nil)
            #expect(obj?["description_validation"] == nil)
            let wireActions = obj?["chat_quick_actions"] as? [[String: Any]]
            #expect(wireActions?.count == 2)
            #expect(wireActions?.first?["text"] as? String == "Explain")
            #expect(wireActions?.first?["prompt"] as? String == "Explain ")

            // And the client parser round-trips it back into metadata.
            let meta = try #require(RemoteProviderService.parseAgentMetadata(from: data))
            #expect(meta.quickActions?.count == 2)
            #expect(meta.quickActions?.first?.text == "Explain")

            _ = await AgentManager.shared.delete(id: hostAgentId)
        }
    }

    /// A client only knows the chat defaults, so the Orchestrator's own
    /// configure-oriented ones go over the wire; other agents keep nil.
    @Test func clientQuickActions_sendsTheOrchestratorsDefaults() {
        let orchestrator = HTTPHandler.clientQuickActions(for: .default)
        #expect(orchestrator == AgentQuickAction.defaultConfigurationQuickActions)
        #expect(orchestrator?.isEmpty == false)

        let plain = Agent(id: UUID(), name: "Plain", description: "", isBuiltIn: false)
        #expect(HTTPHandler.clientQuickActions(for: plain) == nil)

        var hidden = Agent.default
        hidden.chatQuickActions = []
        #expect(HTTPHandler.clientQuickActions(for: hidden)?.isEmpty == true)

        var hiddenWithOwn = plain
        hiddenWithOwn.chatQuickActions = [AgentQuickAction(icon: "star", text: "Kept", prompt: "Kept")]
        hiddenWithOwn.chatQuickActionsHidden = true
        #expect(HTTPHandler.clientQuickActions(for: hiddenWithOwn)?.isEmpty == true)
    }

    // MARK: - Test Server Bootstrap

    private struct TestServer {
        let group: MultiThreadedEventLoopGroup
        let channel: Channel
        let lease: HTTPServerTestLease
        let host: String
        let port: Int

        func shutdown() async {
            _ = try? await channel.close()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
        }
    }

    private func startServer() async throws -> TestServer {
        let config = ServerConfiguration.default
        let lease = await HTTPServerTestLock.shared.acquire()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 256)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(
                            HTTPHandler(
                                configuration: config,
                                apiKeyValidator: .empty,
                                eventLoop: channel.eventLoop,
                                trustLoopback: true
                            )
                        )
                    }
                }
                .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)

            let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            let port = ch.localAddress?.port ?? 0
            return TestServer(group: group, channel: ch, lease: lease, host: "127.0.0.1", port: port)
        } catch {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
            throw error
        }
    }

    private struct RuntimeSettingsResponse: Decodable {
        let status: String
        let settings: VMLXServerRuntimeSettings
        let effects: RuntimeSettingsEffects?
    }

    private struct RuntimeSettingsEffects: Decodable {
        let loadedModelRefreshNeeded: Bool?
        let runtimeConfigInvalidated: Bool?
        let compiledDecodeRestartRequired: Bool?

        private enum CodingKeys: String, CodingKey {
            case loadedModelRefreshNeeded = "loaded_model_refresh_needed"
            case runtimeConfigInvalidated = "runtime_config_invalidated"
            case compiledDecodeRestartRequired = "compiled_decode_restart_required"
        }
    }

    private func putRuntimeSettings(
        _ settings: VMLXServerRuntimeSettings,
        server: TestServer
    ) async throws -> (Data, URLResponse) {
        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/admin/runtime-settings")!
        )
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.presentOsaurusAppToken()
        request.httpBody = try JSONEncoder().encode(settings)
        return try await URLSession.shared.data(for: request)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-runtime-settings-endpoint-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func withOverriddenRuntimeSettingsDirectory(
        _ dir: URL,
        _ body: @MainActor @Sendable () async throws -> Void
    ) async throws {
        try await ServerConfigStoreTestLock.shared.run {
            let previous = ServerRuntimeSettingsStore.overrideDirectory
            ServerRuntimeSettingsStore.overrideDirectory = dir
            ServerRuntimeSettingsStore.invalidateSnapshot()
            defer {
                ServerRuntimeSettingsStore.overrideDirectory = previous
                ServerRuntimeSettingsStore.invalidateSnapshot()
                try? FileManager.default.removeItem(at: dir)
            }
            try await body()

        }
    }
}
