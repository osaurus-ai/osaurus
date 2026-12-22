//
//  TrexLiveEndToEndTests.swift
//  OsaurusCoreTests
//
//  Exhaustive live end-to-end verification of Osaurus-on-TREX:
//    1. Always-on live `TrexEmbeddingBackend` on bundled `potion-base-4M`
//       (15 MB static Model2Vec, zero network downloads).
//    2. Always-on live SwiftNIO `OsaurusServer` / `HTTPHandler` TREX routing,
//       `/health` & `/admin/cache-stats` telemetry, and `json_schema` /
//       `logprobs` request validation.
//    3. Gated (`OSAURUS_TREX_LIVE_MODEL`) full-stack real-model proof:
//       - Test A: Direct `TrexTextBackend` multi-turn SSD `trex_prefix` cache
//         cold->warm hit, `cacheTopology`, `memoryTelemetry`, `probeNextToken`,
//         `probeChoice`, `json_schema` grammar-constrained decoding, live
//         `logprobs`/`topLogprobs`, and live runtime controls + unload.
//       - Test B: Real SwiftNIO `OsaurusServer` multi-protocol HTTP/SSE/NDJSON
//         proof across OpenAI `/v1/chat/completions` (stream + non-stream),
//         OpenResponses `/v1/responses`, Anthropic `/v1/messages`, Ollama
//         `/api/chat`, `/health`, and `/admin/cache-stats`.
//

import Foundation
@preconcurrency import MLXLMCommon
import Testing

@testable import OsaurusCore

#if canImport(TrexLM)
import TrexLM
#endif

/// Process-wide serialization lock for tests that mutate `LocalRuntimeBackends`
/// global registration slots across distinct Swift Testing suites.
actor TrexBackendRegistryTestLock {
    static let shared = TrexBackendRegistryTestLock()

    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        if locked {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                waiters.append(cont)
            }
        } else {
            locked = true
        }
        defer {
            if let next = waiters.first {
                waiters.removeFirst()
                next.resume()
            } else {
                locked = false
            }
        }
        return try await body()
    }
}

@Suite("TREX Live End-to-End Verification", .serialized)
struct TrexLiveEndToEndTests {

    // MARK: - Helpers

    private static var liveModelPath: String? {
        guard let raw = ProcessInfo.processInfo.environment["OSAURUS_TREX_LIVE_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        return raw
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count && !a.isEmpty)
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in 0 ..< a.count {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            normA += x * x
            normB += y * y
        }
        let denom = sqrt(normA) * sqrt(normB)
        return denom > 0 ? Float(dot / denom) : 0
    }

    private static func l2Norm(_ v: [Float]) -> Float {
        let sumSq = v.reduce(0.0) { $0 + Double($1) * Double($1) }
        return Float(sqrt(sumSq))
    }

    private static func locateBundledPotionModel() -> URL? {
        if let bundled = VMLXModel2VecEmbedder.bundledModelDirectory(modelName: EmbeddingService.modelName),
            FileManager.default.fileExists(atPath: bundled.appendingPathComponent("model.safetensors").path)
        {
            return bundled
        }
        let fallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Service
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // OsaurusCore
            .appendingPathComponent("EmbeddingModels/potion-base-4M", isDirectory: true)
            .standardizedFileURL
        if FileManager.default.fileExists(atPath: fallback.appendingPathComponent("model.safetensors").path) {
            return fallback
        }
        return nil
    }

    private static func countFiles(in directory: URL) -> (count: Int, totalBytes: UInt64) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
            let enumerator = fm.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else { return (0, 0) }
        var count = 0
        var totalBytes: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true
            else { continue }
            count += 1
            totalBytes &+= UInt64(max(0, values.fileSize ?? 0))
        }
        return (count, totalBytes)
    }

    private actor InvocationCounter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    private struct CountingModelService: ModelService {
        let counter: InvocationCounter
        private let base = FakeModelService(supportedModel: "trex-http-fixture", completeText: "ok")
        var id: String { base.id }
        func isAvailable() -> Bool { true }
        func handles(requestedModel: String?) -> Bool { base.handles(requestedModel: requestedModel) }
        func generateOneShot(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?
        ) async throws -> String {
            await counter.increment()
            return "ok"
        }
        func streamDeltas(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?,
            stopSequences: [String]
        ) async throws -> AsyncThrowingStream<String, Error> {
            await counter.increment()
            return try await base.streamDeltas(
                messages: messages,
                parameters: parameters,
                requestedModel: requestedModel,
                stopSequences: stopSequences
            )
        }
    }

    // MARK: - 1. Always-On Live TrexEmbeddingBackend on Bundled potion-base-4M

    #if canImport(TrexLM)
    @Test func liveTrexEmbeddingBackendRunsBundledPotionBase4M() async throws {
        let modelDir = try #require(
            Self.locateBundledPotionModel(),
            "Bundled EmbeddingModels/potion-base-4M not found"
        )
        await TrexBackendRegistryTestLock.shared.withLock {
            TrexAuxiliaryRegistration.registerIfAvailable()
            #expect(LocalRuntimeBackends.isTrexEmbeddingAvailable == true)
        }

        defer {
            Task {
                await TrexEmbeddingBackend.shared.unload(modelId: nil)
            }
        }

        let request = LocalEmbeddingRequest(
            modelId: "minishlab/potion-base-4M",
            directory: modelDir,
            texts: ["cat", "kitten", "quantum chromodynamics"],
            role: .raw,
            pooling: .mean,
            dimensions: nil,
            normalize: true
        )
        let result = try await TrexEmbeddingBackend.shared.embed(request)
        #expect(result.embeddings.count == 3)
        #expect(result.dimension == 128)

        var norms: [Float] = []
        for (idx, vec) in result.embeddings.enumerated() {
            #expect(vec.count == 128, "Vector \(idx) dimension mismatch")
            let allFinite = vec.allSatisfy(\.isFinite)
            #expect(allFinite, "Vector \(idx) contains non-finite values")
            let norm = Self.l2Norm(vec)
            norms.append(norm)
            #expect(abs(norm - 1.0) < 1e-3, "Vector \(idx) L2 norm \(norm) is not unit length")
        }

        let simCatKitten = Self.cosineSimilarity(result.embeddings[0], result.embeddings[1])
        let simCatQCD = Self.cosineSimilarity(result.embeddings[0], result.embeddings[2])
        #expect(
            simCatKitten > simCatQCD + 0.1,
            "Expected cos(cat, kitten)=\(simCatKitten) > cos(cat, qcd)=\(simCatQCD) + 0.1"
        )

        print(
            "[TREX-LIVE-RECEIPT][Embedding] model=potion-base-4M dim=\(result.dimension) "
                + "norms=\(norms.map { String(format: "%.5f", $0) }) "
                + "cos(cat,kitten)=\(String(format: "%.4f", simCatKitten)) "
                + "cos(cat,qcd)=\(String(format: "%.4f", simCatQCD)) "
                + "margin=\(String(format: "%.4f", simCatKitten - simCatQCD)) "
                + "promptTokens=\(result.promptTokenCount ?? 0)"
        )

        await TrexEmbeddingBackend.shared.unload(modelId: "minishlab/potion-base-4M")
    }
    #endif

    // MARK: - 2. Always-On Live SwiftNIO HTTPHandler TREX Telemetry, Schema & Logprobs Validation

    @Test func liveHTTPHandlerHealthCacheStatsAndTrexSchemaValidation() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            TrexRegistration.register()

            let previousBackendSettings = LocalRuntimeBackendStore.shared.settings()
            LocalRuntimeBackendStore.shared.setOverride(.trex, modelId: "trex-http-fixture")
            defer {
                LocalRuntimeBackendStore.shared.save(previousBackendSettings)
            }

            let counter = InvocationCounter()
            let chatEngine = ChatEngine(
                services: [CountingModelService(counter: counter)],
                installedModelsProvider: { [] },
                remoteServicesProvider: { [] },
                source: .httpAPI
            )
            let server = try await startChatStreamingTestServer(with: chatEngine, trustLoopback: true)
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            do {
                let base = "http://\(server.host):\(server.port)"

                // A. GET /health returns valid JSON with TREX telemetry block
                let (healthData, healthResp) = try await session.data(from: URL(string: "\(base)/health")!)
                #expect((healthResp as? HTTPURLResponse)?.statusCode == 200)
                let healthObj = try #require(
                    JSONSerialization.jsonObject(with: healthData) as? [String: Any]
                )
                #expect(healthObj["status"] as? String == "healthy")
                let healthTrex = try #require(healthObj["trex"] as? [String: Any])
                #expect(healthTrex["linked"] as? Bool == LocalRuntimeBackends.isTrexLinked)
                #expect(healthTrex["available"] as? Bool == LocalRuntimeBackends.isTrexTextAvailable)
                #expect(healthTrex["resident_models"] as? [String] != nil)

                // B. GET /admin/cache-stats returns valid JSON with TREX telemetry block
                let (statsData, statsResp) = try await session.data(
                    from: URL(string: "\(base)/admin/cache-stats")!
                )
                #expect((statsResp as? HTTPURLResponse)?.statusCode == 200)
                let statsObj = try #require(
                    JSONSerialization.jsonObject(with: statsData) as? [String: Any]
                )
                let statsTrex = try #require(statsObj["trex"] as? [String: Any])
                #expect(statsTrex["linked"] as? Bool == LocalRuntimeBackends.isTrexLinked)
                #expect(statsTrex["available"] as? Bool == LocalRuntimeBackends.isTrexTextAvailable)
                #expect(statsTrex["resident_models"] as? [String] != nil)

                print(
                    "[TREX-LIVE-RECEIPT][HTTP-Admin] /health status=200 trex.linked=\(healthTrex["linked"] ?? "nil") "
                        + "trex.available=\(healthTrex["available"] ?? "nil") "
                        + "/admin/cache-stats status=200 trex.linked=\(statsTrex["linked"] ?? "nil")"
                )

                // C. Invalid response_format json_schema rejected with HTTP 400 on /v1/chat/completions
                //    and /v1/responses BEFORE invoking any inference engine (routed via TrexBundleInspector
                //    when TrexLM is linked, vMLX JSONSchemaGrammar when unlinked).
                let invalidSchemaBodies: [(path: String, body: [String: Any])] = [
                    (
                        "/v1/chat/completions",
                        [
                            "model": "trex-http-fixture",
                            "stream": true,
                            "messages": [["role": "user", "content": "hi"]],
                            "response_format": [
                                "type": "json_schema",
                                "json_schema": [
                                    "name": "broken_ref",
                                    "schema": ["$ref": "#/$defs/DoesNotExist"],
                                ],
                            ],
                        ]
                    ),
                    (
                        "/v1/responses",
                        [
                            "model": "trex-http-fixture",
                            "stream": true,
                            "input": "hi",
                            "text": [
                                "format": [
                                    "type": "json_schema",
                                    "name": "broken_ref",
                                    "schema": ["$ref": "#/$defs/DoesNotExist"],
                                ]
                            ],
                        ]
                    ),
                ]
                for (path, payload) in invalidSchemaBodies {
                    var req = URLRequest(url: URL(string: "\(base)\(path)")!)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 30
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("false", forHTTPHeaderField: "X-Persist")
                    req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                    let (data, resp) = try await session.data(for: req)
                    let http = try #require(resp as? HTTPURLResponse)
                    #expect(http.statusCode == 400, "Expected 400 for invalid json_schema on \(path)")
                    let text = String(decoding: data, as: UTF8.self)
                    #expect(!text.contains("data: "), "Invalid schema must fail before SSE head on \(path)")
                    let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    #expect(obj["error"] != nil)
                }
                #expect(await counter.count == 0, "Invalid json_schema must not invoke inference engine")

                // D. Logprobs bounds validation on /v1/chat/completions
                var badLogprobsReq = URLRequest(url: URL(string: "\(base)/v1/chat/completions")!)
                badLogprobsReq.httpMethod = "POST"
                badLogprobsReq.timeoutInterval = 30
                badLogprobsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                badLogprobsReq.setValue("false", forHTTPHeaderField: "X-Persist")
                badLogprobsReq.httpBody = try JSONSerialization.data(withJSONObject: [
                    "model": "trex-http-fixture",
                    "messages": [["role": "user", "content": "hi"]],
                    "logprobs": true,
                    "top_logprobs": 25,
                ])
                let (_, badLogprobsResp) = try await session.data(for: badLogprobsReq)
                #expect((badLogprobsResp as? HTTPURLResponse)?.statusCode == 400)
                #expect(await counter.count == 0)

                // Valid logprobs (top_logprobs: 3) is admitted when TREX is linked and rejected (400) on vMLX-only.
                var validLogprobsReq = URLRequest(url: URL(string: "\(base)/v1/chat/completions")!)
                validLogprobsReq.httpMethod = "POST"
                validLogprobsReq.timeoutInterval = 30
                validLogprobsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                validLogprobsReq.setValue("false", forHTTPHeaderField: "X-Persist")
                validLogprobsReq.httpBody = try JSONSerialization.data(withJSONObject: [
                    "model": "trex-http-fixture",
                    "stream": false,
                    "messages": [["role": "user", "content": "hi"]],
                    "logprobs": true,
                    "top_logprobs": 3,
                ])
                let (_, validLogprobsResp) = try await session.data(for: validLogprobsReq)
                let validStatus = try #require((validLogprobsResp as? HTTPURLResponse)?.statusCode)
                #if canImport(TrexLM)
                    #expect(validStatus == 200)
                    #expect(await counter.count == 1)
                #else
                    #expect(validStatus == 400)
                    #expect(await counter.count == 0)
                #endif
            } catch {
                await server.shutdown()
                throw error
            }
            await server.shutdown()
        }
    }

    // MARK: - 3. Full-Stack Live Real-Model Suite (gated on OSAURUS_TREX_LIVE_MODEL)

    #if canImport(TrexLM)
    private struct MathSchemaAnswer: Decodable {
        let answer: Int
        let ok: Bool
    }

    private func collectBackendStream(
        _ stream: ModelRuntimeEventStream
    ) async throws -> (
        text: String,
        reasoning: String,
        promptTokens: Int,
        generatedTokens: Int,
        cachedTokens: Int,
        cacheTier: String?,
        cacheRestoreMs: Double?,
        stopReason: String?,
        logprobs: [LocalStreamTokenLogprob],
        ttftSeconds: Double,
        totalSeconds: Double
    ) {
        let started = ContinuousClock.now
        var firstTokenSeconds: Double?
        var text = ""
        var reasoning = ""
        var promptTokens = 0
        var generatedTokens = 0
        var cachedTokens = 0
        var cacheTier: String?
        var cacheRestoreMs: Double?
        var stopReason: String?
        var logprobs: [LocalStreamTokenLogprob] = []

        for try await event in stream.events {
            switch event {
            case .tokens(let chunk):
                if firstTokenSeconds == nil && !chunk.isEmpty {
                    let elapsed = ContinuousClock.now - started
                    firstTokenSeconds = Double(elapsed.components.seconds)
                        + Double(elapsed.components.attoseconds) / 1e18
                }
                text += chunk
            case .reasoning(let chunk):
                reasoning += chunk
            case .inputTokenCount(let count):
                promptTokens = max(promptTokens, count)
            case .cachedInputTokenCount(let count):
                cachedTokens = max(cachedTokens, count)
            case .completionMetadata(let meta):
                cacheTier = meta.cacheTier ?? cacheTier
                cacheRestoreMs = meta.cacheRestoreMs ?? cacheRestoreMs
            case .completionInfo(let count, _, _, let stop, _, _):
                generatedTokens = count
                stopReason = stop
            case .logprobs(let items):
                logprobs.append(contentsOf: items)
            case .prefillProgress, .toolInvocation, .toolCallProgress, .reasoningBudget:
                break
            }
        }
        await stream.waitForProducerDrain()
        let total = ContinuousClock.now - started
        let totalSeconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
        return (
            text: text,
            reasoning: reasoning,
            promptTokens: promptTokens,
            generatedTokens: generatedTokens,
            cachedTokens: cachedTokens,
            cacheTier: cacheTier,
            cacheRestoreMs: cacheRestoreMs,
            stopReason: stopReason,
            logprobs: logprobs,
            ttftSeconds: firstTokenSeconds ?? totalSeconds,
            totalSeconds: totalSeconds
        )
    }

    @Test(
        "Test A: Direct TrexTextBackend Multi-Turn SSD Prefix Cache, Telemetry, Probes, Grammar, Logprobs & Controls",
        .enabled(
            if: TrexLiveEndToEndTests.liveModelPath != nil,
            "Set OSAURUS_TREX_LIVE_MODEL to a local model directory to run live TREX inference tests."
        )
    )
    func liveTrexTextBackendMultiTurnCacheProbesGrammarLogprobsAndControls() async throws {
        let modelPath = try #require(Self.liveModelPath)
        let modelURL = URL(fileURLWithPath: modelPath, isDirectory: true).standardizedFileURL
        #expect(FileManager.default.fileExists(atPath: modelURL.path), "Model path missing: \(modelURL.path)")

        let runId = UUID().uuidString.prefix(8)
        let tempCacheRoot = URL(fileURLWithPath: "/tmp/trex-live-cache-\(runId)", isDirectory: true)
        let tempConfigDir = URL(fileURLWithPath: "/tmp/trex-live-cfg-\(runId)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCacheRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempConfigDir, withIntermediateDirectories: true)

        try await TrexBackendRegistryTestLock.shared.withLock {
        let prevSettingsOverride = ServerRuntimeSettingsStore.overrideDirectory
        let prevBackendSettings = LocalRuntimeBackendStore.shared.settings()

        defer {
            ServerRuntimeSettingsStore.overrideDirectory = prevSettingsOverride
            ServerRuntimeSettingsStore.invalidateSnapshot()
            LocalRuntimeBackendStore.shared.save(prevBackendSettings)
            try? FileManager.default.removeItem(at: tempCacheRoot)
            try? FileManager.default.removeItem(at: tempConfigDir)
        }

        TrexRegistration.register()
        TrexAuxiliaryRegistration.registerIfAvailable()
        await TrexTextBackend.shared.unloadAll()

        // Isolate runtime settings to SSD-only prefix cache under /tmp/trex-live-cache-<uuid>
        ServerRuntimeSettingsStore.overrideDirectory = tempConfigDir
        var runtimeSettings = VMLXServerRuntimeSettings()
        runtimeSettings.cache.prefix.enabled = true
        runtimeSettings.cache.pagedKV.enabled = false
        runtimeSettings.cache.blockDisk.enabled = true
        runtimeSettings.cache.blockDisk.directory = tempCacheRoot.path
        runtimeSettings.cache.blockDisk.maxSizePercent = nil
        runtimeSettings.cache.blockDisk.maxSizeGB = 2.0
        runtimeSettings.mtp.mode = .off
        ServerRuntimeSettingsStore.overrideSnapshotInMemory(runtimeSettings)

        var backendSettings = LocalRuntimeBackendSettings()
        backendSettings.defaultChoice = .trex
        LocalRuntimeBackendStore.shared.save(backendSettings)

        let modelName = "trex-live-qwen3-\(runId)"
        let trexPrefixDir = TrexTextBackend.trexPrefixCacheDirectory(baseDirectory: tempCacheRoot)
        let prefixPlan = LocalPrefixCachePlan.ssd(
            directory: trexPrefixDir,
            budgetBytes: 2 * 1_073_741_824
        )

        // Shared 300+ token system + context prompt to guarantee prefix-cache block materialization
        let sharedSystemPrompt = """
        You are TREX Live Verification Assistant operating inside OsaurusCore on Apple Silicon.
        Follow every specification strictly and answer concisely with factual accuracy.
        System Reference Ledger (Deterministic Context Block):
        - Section 01: Container formats include safetensors, GGUF v3, MLX affine quantized weights, JANG mixed-precision manifests, JANGH Hadamard-rotated codebooks, JANGHT trellis-quantized MoE experts, NVFP4, MXFP4, MXFP8, FP8, EXL3, and Bonsai packed ternary layers.
        - Section 02: Prefix caching operates in isolated backend-owned directories (`trex_prefix`) so TREX checkpoints never collide with vMLX SQLite block indices. Default cache policy is SSD-only (`pagedKV=false`, `blockDisk=true`) with write-behind asynchronous flushing and chain-aware quota eviction.
        - Section 03: Speculative execution supports bundled native MTP, DFlash 2, DSpark, DFly 2, EAGLE-3, and Dual drafters controlled by TREX's adaptive depth governor without altering output distribution under greedy or seeded sampling.
        - Section 04: Structured generation compiles JSON Schema directly into a finite-state token mask at decode time, guaranteeing syntactically valid JSON objects with exact required fields, strict property types, and `additionalProperties: false` enforcement.
        - Section 05: Read-only probability probes (`probeNextToken` and `probeChoice`) evaluate exact next-token and prefix-trie candidate log-probabilities directly over raw logits without mutating conversation state.
        - Section 06: Runtime telemetry surfaces active GPU bytes, resident working set, cache-layer topology (full KV, sliding-window SWA, and recurrent layers), hit/miss counters, restored token counts, and SSD byte occupancy.
        - Section 07: Live controls support updating protected conversation chains, continuous batch concurrency limits, dynamic SSD disk quotas, memory-pressure RAM eviction, prefix-cache clearing, and clean model unload draining active leases.
        Always keep answers brief and direct.
        """

        do {
            // --- Turn 1 (Cold) ---
            let turn1Messages: [LocalChatMessage] = [
                LocalChatMessage(role: .system, content: sharedSystemPrompt),
                LocalChatMessage(
                    role: .user,
                    content: "According to Section 02, what is the isolated prefix cache subdirectory name? Reply in under 12 words."
                ),
            ]
            let turn1Req = LocalGenerationRequest(
                modelId: modelName,
                modelName: modelName,
                directory: modelURL,
                messages: turn1Messages,
                sampling: LocalResolvedSampling(temperature: 0, maxTokens: 24),
                maxTokensExplicit: true,
                prefixCache: prefixPlan,
                conversationChainId: "live-chain-1",
                suppressProgressUI: true,
                cacheStableRoot: true,
                thinking: false
            )
            let turn1Stream = try await TrexTextBackend.shared.generate(turn1Req)
            let turn1 = try await collectBackendStream(turn1Stream)
            #expect(!turn1.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(turn1.promptTokens >= 200, "Expected >= 200 prompt tokens, got \(turn1.promptTokens)")
            #expect(turn1.generatedTokens > 0)

            let topology = await TrexTextBackend.shared.cacheTopology(modelName: modelName)
            let unwrappedTopo = try #require(topology, "Expected live cacheTopology() != nil")
            #expect(unwrappedTopo.layerCount > 0)
            #expect(unwrappedTopo.kvLayerCount > 0)

            let memTelemetry = await TrexTextBackend.shared.memoryTelemetry(modelName: modelName)
            #expect(memTelemetry.residentWeightBytes > 0 || memTelemetry.activeGPUBytes > 0)

            // Wait briefly for write-behind SSD writer to flush prefix files under <tempDir>/trex_prefix
            var diskSnapshot = Self.countFiles(in: trexPrefixDir)
            for _ in 0 ..< 40 where diskSnapshot.count == 0 {
                try await Task.sleep(for: .milliseconds(100))
                diskSnapshot = Self.countFiles(in: trexPrefixDir)
            }
            #expect(
                diskSnapshot.count > 0 && diskSnapshot.totalBytes > 0,
                "Expected SSD prefix cache files under \(trexPrefixDir.path)"
            )

            // --- Turn 2 (Warm continuation on same cacheChainId) ---
            let turn2Messages = turn1Messages + [
                LocalChatMessage(role: .assistant, content: turn1.text),
                LocalChatMessage(
                    role: .user,
                    content: "Now name the two probe APIs from Section 05 in under 10 words."
                ),
            ]
            let turn2Req = LocalGenerationRequest(
                modelId: modelName,
                modelName: modelName,
                directory: modelURL,
                messages: turn2Messages,
                sampling: LocalResolvedSampling(temperature: 0, maxTokens: 24),
                maxTokensExplicit: true,
                prefixCache: prefixPlan,
                conversationChainId: "live-chain-1",
                suppressProgressUI: true,
                cacheStableRoot: true,
                thinking: false
            )
            let turn2Stream = try await TrexTextBackend.shared.generate(turn2Req)
            let turn2 = try await collectBackendStream(turn2Stream)
            #expect(!turn2.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(turn2.cachedTokens > 0, "Expected Turn 2 warm SSD prefix-cache hit (cachedTokens > 0)")

            let usageAfterTurn2 = await TrexTextBackend.shared.cacheUsage(modelName: modelName)
            #expect(
                usageAfterTurn2.diskBytes > 0 || usageAfterTurn2.hitCount > 0,
                "Expected live cacheUsage() to reflect SSD bytes or hit count"
            )

            print(
                "[TREX-LIVE-RECEIPT][Turn1-Cold] promptTokens=\(turn1.promptTokens) genTokens=\(turn1.generatedTokens) "
                    + "cachedTokens=\(turn1.cachedTokens) ttftMs=\(String(format: "%.1f", turn1.ttftSeconds * 1000)) "
                    + "ssdFiles=\(diskSnapshot.count) ssdBytes=\(diskSnapshot.totalBytes) "
                    + "text=\(turn1.text.trimmingCharacters(in: .whitespacesAndNewlines).debugDescription)"
            )
            print(
                "[TREX-LIVE-RECEIPT][Turn2-Warm] promptTokens=\(turn2.promptTokens) genTokens=\(turn2.generatedTokens) "
                    + "cachedTokens=\(turn2.cachedTokens) cacheTier=\(turn2.cacheTier ?? "nil") "
                    + "restoreMs=\(turn2.cacheRestoreMs.map { String(format: "%.2f", $0) } ?? "nil") "
                    + "ttftMs=\(String(format: "%.1f", turn2.ttftSeconds * 1000)) "
                    + "usageDiskBytes=\(usageAfterTurn2.diskBytes) usageHits=\(usageAfterTurn2.hitCount) "
                    + "text=\(turn2.text.trimmingCharacters(in: .whitespacesAndNewlines).debugDescription)"
            )
            print(
                "[TREX-LIVE-RECEIPT][Topology] summary=\"\(unwrappedTopo.summary)\" "
                    + "residentWeightBytes=\(memTelemetry.residentWeightBytes) activeGPUBytes=\(memTelemetry.activeGPUBytes)"
            )

            // --- Live probeNextToken + greedy match ---
            let probeMessages = [
                LocalChatMessage(
                    role: .user,
                    content: "What is the capital of France? Reply with one word only."
                )
            ]
            let nextProbe = try await TrexTextBackend.shared.probeNextToken(
                LocalNextTokenProbeRequest(
                    modelName: modelName,
                    directory: modelURL,
                    messages: probeMessages,
                    thinking: false,
                    topK: 5
                )
            )
            #expect(nextProbe.promptTokenCount > 0)
            #expect(!nextProbe.topTokens.isEmpty)
            let topProbed = try #require(nextProbe.topTokens.first)
            #expect(topProbed.logProb.isFinite && topProbed.logProb <= 0.0)

            let greedyCheckStream = try await TrexTextBackend.shared.generate(
                LocalGenerationRequest(
                    modelId: modelName,
                    modelName: modelName,
                    directory: modelURL,
                    messages: probeMessages,
                    sampling: LocalResolvedSampling(temperature: 0, maxTokens: 4),
                    maxTokensExplicit: true,
                    prefixCache: prefixPlan,
                    suppressProgressUI: true,
                    skipPrefixCache: true,
                    thinking: false,
                    logprobs: true,
                    topLogprobs: 1
                )
            )
            let greedyCheck = try await collectBackendStream(greedyCheckStream)
            let firstGeneratedLogprob = try #require(greedyCheck.logprobs.first)
            #expect(
                firstGeneratedLogprob.tokenId == topProbed.tokenId
                    || greedyCheck.text.hasPrefix(topProbed.token),
                "Expected probeNextToken top (\(topProbed.tokenId): \(topProbed.token.debugDescription)) to match greedy first token (\(String(describing: firstGeneratedLogprob.tokenId)): \(firstGeneratedLogprob.token.debugDescription))"
            )
            print(
                "[TREX-LIVE-RECEIPT][ProbeNextToken] promptTokens=\(nextProbe.promptTokenCount) "
                    + "topK=\(nextProbe.topTokens.count) topToken=\(topProbed.token.debugDescription) "
                    + "topTokenId=\(topProbed.tokenId) logProb=\(String(format: "%.4f", topProbed.logProb)) "
                    + "greedyFirstId=\(String(describing: firstGeneratedLogprob.tokenId)) "
                    + "greedyText=\(greedyCheck.text.debugDescription)"
            )

            // --- Live probeChoice over ["alpha", "beta", "gamma"] ---
            let choiceProbe = try await TrexTextBackend.shared.probeChoice(
                LocalChoiceProbeRequest(
                    modelName: modelName,
                    directory: modelURL,
                    messages: [
                        LocalChatMessage(
                            role: .user,
                            content: "Choose one Greek letter: alpha, beta, or gamma. Answer with one word."
                        )
                    ],
                    thinking: false,
                    choices: ["alpha", "beta", "gamma"]
                )
            )
            #expect(choiceProbe.scores.count == 3)
            #expect(choiceProbe.bestIndex != nil)
            for score in choiceProbe.scores {
                #expect(score.logProb.isFinite && score.logProb <= 0.0)
                #expect(score.tokenCount > 0)
            }
            let maxLogProb = try #require(choiceProbe.scores.map { Double($0.logProb) }.max())
            let expWeights = choiceProbe.scores.map { exp(Double($0.logProb) - maxLogProb) }
            let weightSum = expWeights.reduce(0.0, +)
            let normalizedProbs = expWeights.map { $0 / weightSum }
            let probSum = normalizedProbs.reduce(0.0, +)
            #expect(abs(probSum - 1.0) < 1e-3, "Normalized choice probabilities must sum to 1.0 (got \(probSum))")
            print(
                "[TREX-LIVE-RECEIPT][ProbeChoice] bestIndex=\(choiceProbe.bestIndex ?? -1) "
                    + "choices=\(zip(choiceProbe.scores, normalizedProbs).map { "\($0.choice):lp=\(String(format: "%.3f", $0.logProb)),p=\(String(format: "%.4f", $1))" }) "
                    + "probSum=\(String(format: "%.6f", probSum))"
            )

            // --- Live json_schema grammar-constrained generation ---
            let schemaResponseFormat = """
            {"type":"json_schema","json_schema":{"name":"math_check","strict":true,"schema":{"type":"object","properties":{"answer":{"type":"integer"},"ok":{"type":"boolean"}},"required":["answer","ok"],"additionalProperties":false}}}
            """
            let grammarStream = try await TrexTextBackend.shared.generate(
                LocalGenerationRequest(
                    modelId: modelName,
                    modelName: modelName,
                    directory: modelURL,
                    messages: [
                        LocalChatMessage(
                            role: .user,
                            content: "Compute 2 + 2. Return a JSON object with integer answer and boolean ok."
                        )
                    ],
                    sampling: LocalResolvedSampling(temperature: 0, maxTokens: 48),
                    maxTokensExplicit: true,
                    prefixCache: prefixPlan,
                    suppressProgressUI: true,
                    skipPrefixCache: true,
                    thinking: false,
                    responseFormatJSON: schemaResponseFormat
                )
            )
            let grammarResult = try await collectBackendStream(grammarStream)
            let grammarJSONData = Data(grammarResult.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
            let decodedStrict = try JSONDecoder().decode(MathSchemaAnswer.self, from: grammarJSONData)
            let rawGrammarObj = try #require(
                JSONSerialization.jsonObject(with: grammarJSONData) as? [String: Any]
            )
            #expect(Set(rawGrammarObj.keys) == Set(["answer", "ok"]))
            print(
                "[TREX-LIVE-RECEIPT][JsonSchema] raw=\(grammarResult.text.trimmingCharacters(in: .whitespacesAndNewlines)) "
                    + "parsed=(answer:\(decodedStrict.answer), ok:\(decodedStrict.ok))"
            )

            // --- Live logprobs: true, topLogprobs: 3 ---
            let logprobsStream = try await TrexTextBackend.shared.generate(
                LocalGenerationRequest(
                    modelId: modelName,
                    modelName: modelName,
                    directory: modelURL,
                    messages: [
                        LocalChatMessage(role: .user, content: "Count from 1 to 5 separated by spaces.")
                    ],
                    sampling: LocalResolvedSampling(temperature: 0, maxTokens: 16),
                    maxTokensExplicit: true,
                    prefixCache: prefixPlan,
                    suppressProgressUI: true,
                    skipPrefixCache: true,
                    thinking: false,
                    logprobs: true,
                    topLogprobs: 3
                )
            )
            let logprobsResult = try await collectBackendStream(logprobsStream)
            #expect(!logprobsResult.logprobs.isEmpty, "Expected live .logprobs events")
            for item in logprobsResult.logprobs {
                #expect(item.logprob.isFinite && item.logprob <= 0.0)
                #expect(!item.topLogprobs.isEmpty && item.topLogprobs.count <= 3)
                for alt in item.topLogprobs {
                    #expect(alt.logprob.isFinite && alt.logprob <= 0.0)
                }
            }
            print(
                "[TREX-LIVE-RECEIPT][Logprobs] count=\(logprobsResult.logprobs.count) "
                    + "firstToken=\(logprobsResult.logprobs[0].token.debugDescription) "
                    + "firstLP=\(String(format: "%.4f", logprobsResult.logprobs[0].logprob)) "
                    + "topCount=\(logprobsResult.logprobs[0].topLogprobs.count)"
            )

            // --- Live runtime controls + unload ---
            await TrexTextBackend.shared.setProtectedChains(["live-chain-1"])
            await TrexTextBackend.shared.updateMaxBatchSize(2, modelName: modelName)
            await TrexTextBackend.shared.updateDiskQuota(budgetBytes: 512 * 1_048_576, directory: nil)
            let reclaimed = await TrexTextBackend.shared.evictRamForPressure(targetFreeBytes: nil)
            try await TrexTextBackend.shared.clearPrefixCache(modelName: modelName, scope: .all)
            let didUnload = await TrexTextBackend.shared.unload(modelName: modelName)
            #expect(didUnload == true)
            let residentsAfterUnload = await TrexTextBackend.shared.residentModelNames()
            #expect(residentsAfterUnload.isEmpty)
            print(
                "[TREX-LIVE-RECEIPT][Controls] protectedChains=set maxBatch=2 quota=512MiB "
                    + "evictRamReclaimed=\(reclaimed) clearedPrefix=ok unloaded=\(didUnload) "
                    + "residentsAfter=\(residentsAfterUnload)"
            )
        } catch {
            await TrexTextBackend.shared.unloadAll()
            throw error
        }
        }
    }

    @Test(
        "Test B: Live SwiftNIO OsaurusServer Multi-Protocol HTTP/SSE/NDJSON Proof (OSAURUS_ENGINE=trex)",
        .enabled(
            if: TrexLiveEndToEndTests.liveModelPath != nil,
            "Set OSAURUS_TREX_LIVE_MODEL to a local model directory to run live OsaurusServer protocol tests."
        )
    )
    func liveOsaurusServerMultiProtocolHTTPSSENDJSONProof() async throws {
        let modelPath = try #require(Self.liveModelPath)
        let modelURL = URL(fileURLWithPath: modelPath, isDirectory: true).standardizedFileURL
        #expect(FileManager.default.fileExists(atPath: modelURL.path), "Model path missing: \(modelURL.path)")

        let runId = UUID().uuidString.prefix(8)
        let tempModelsRoot = URL(fileURLWithPath: "/tmp/trex-live-models-\(runId)", isDirectory: true)
        let tempCacheRoot = URL(fileURLWithPath: "/tmp/trex-live-http-cache-\(runId)", isDirectory: true)
        let tempConfigDir = URL(fileURLWithPath: "/tmp/trex-live-http-cfg-\(runId)", isDirectory: true)
        let orgDir = tempModelsRoot.appendingPathComponent("mlx-community", isDirectory: true)
        let repoName = "Qwen3-0.6B-4bit"
        let symlinkURL = orgDir.appendingPathComponent(repoName)

        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempCacheRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempConfigDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: modelURL)

        try await TrexBackendRegistryTestLock.shared.withLock {
        let prevSettingsOverride = ServerRuntimeSettingsStore.overrideDirectory
        let prevBackendSettings = LocalRuntimeBackendStore.shared.settings()
        let prevExternalRoots = ExternalModelLocator.testRootsOverride
        let prevLocalOverride = ModelManager.scanLocalModelsOverrideForTests

        let lease = await HTTPServerTestLock.shared.acquire()
        let server = OsaurusServer()
        let session = URLSession(configuration: .ephemeral)

        TrexRegistration.register()
        TrexAuxiliaryRegistration.registerIfAvailable()

        DirectoryPickerService.setProcessModelsDirectoryOverride(tempModelsRoot)
        ExternalModelLocator.testRootsOverride = []
        ModelManager.scanLocalModelsOverrideForTests = nil
        ExternalModelLocator.invalidateInMemory()
        ModelManager.invalidateLocalModelsCache()

        ServerRuntimeSettingsStore.overrideDirectory = tempConfigDir
        var runtimeSettings = VMLXServerRuntimeSettings()
        runtimeSettings.cache.prefix.enabled = true
        runtimeSettings.cache.pagedKV.enabled = false
        runtimeSettings.cache.blockDisk.enabled = true
        runtimeSettings.cache.blockDisk.directory = tempCacheRoot.path
        runtimeSettings.cache.blockDisk.maxSizePercent = nil
        runtimeSettings.cache.blockDisk.maxSizeGB = 2.0
        runtimeSettings.mtp.mode = .off
        ServerRuntimeSettingsStore.overrideSnapshotInMemory(runtimeSettings)

        var backendSettings = LocalRuntimeBackendSettings()
        backendSettings.defaultChoice = .trex
        LocalRuntimeBackendStore.shared.save(backendSettings)

        await ModelRuntime.shared.clearAll()
        await TrexTextBackend.shared.unloadAll()

        let requestedModel = "mlx-community/\(repoName)"
        let discovered = ModelManager.findInstalledModel(named: requestedModel)
        #expect(discovered != nil, "ModelManager did not discover symlinked model at \(symlinkURL.path)")

        var caughtError: Error?
        do {
            try await server.start(
                OsaurusServer.Config(host: "127.0.0.1", port: 0, trustLoopback: true)
            )
            let port = try #require(await server.boundPort())
            let base = "http://127.0.0.1:\(port)"

            func postJSON(_ path: String, body: [String: Any], extraHeaders: [String: String] = [:]) async throws -> (Int, Data) {
                var req = URLRequest(url: URL(string: "\(base)\(path)")!)
                req.httpMethod = "POST"
                req.timeoutInterval = 120
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("false", forHTTPHeaderField: "X-Persist")
                for (k, v) in extraHeaders {
                    req.setValue(v, forHTTPHeaderField: k)
                }
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (data, resp) = try await session.data(for: req)
                let status = try #require((resp as? HTTPURLResponse)?.statusCode)
                return (status, data)
            }

            // 1a. OpenAI POST /v1/chat/completions (stream: true SSE)
            let (sseStatus, sseData) = try await postJSON(
                "/v1/chat/completions",
                body: [
                    "model": requestedModel,
                    "stream": true,
                    "stream_options": ["include_usage": true],
                    "temperature": 0,
                    "max_tokens": 24,
                    "chat_template_kwargs": ["enable_thinking": false],
                    "messages": [["role": "user", "content": "Say hello in three words."]],
                ]
            )
            let sseText = String(decoding: sseData, as: UTF8.self)
            #expect(sseStatus == 200, "OpenAI SSE status=\(sseStatus) body=\(sseText)")
            #expect(sseText.contains("data: "), "OpenAI SSE missing data: chunks")
            #expect(sseText.contains("generation_metrics"), "OpenAI SSE missing generation_metrics")
            #expect(sseText.contains("[DONE]"), "OpenAI SSE missing [DONE]")

            // 1b. OpenAI POST /v1/chat/completions (stream: false JSON)
            let (jsonStatus, jsonData) = try await postJSON(
                "/v1/chat/completions",
                body: [
                    "model": requestedModel,
                    "stream": false,
                    "temperature": 0,
                    "max_tokens": 24,
                    "chat_template_kwargs": ["enable_thinking": false],
                    "messages": [["role": "user", "content": "Reply with the number 42."]],
                ]
            )
            #expect(jsonStatus == 200, "OpenAI JSON status=\(jsonStatus)")
            let jsonObj = try #require(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
            let choices = try #require(jsonObj["choices"] as? [[String: Any]])
            let content = ((choices.first?["message"] as? [String: Any])?["content"] as? String) ?? ""
            #expect(!content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            // 2. OpenResponses POST /v1/responses (stream: true)
            let (respStatus, respData) = try await postJSON(
                "/v1/responses",
                body: [
                    "model": requestedModel,
                    "stream": true,
                    "temperature": 0,
                    "max_output_tokens": 24,
                    "chat_template_kwargs": ["enable_thinking": false],
                    "input": "Reply with one word: pong.",
                ]
            )
            let respText = String(decoding: respData, as: UTF8.self)
            #expect(respStatus == 200, "OpenResponses status=\(respStatus) body=\(respText)")
            #expect(respText.contains("response.created"), "OpenResponses missing response.created")
            #expect(respText.contains("response.output_text.delta"), "OpenResponses missing response.output_text.delta")
            #expect(respText.contains("response.completed"), "OpenResponses missing response.completed")

            // 3. Anthropic POST /v1/messages (stream: true)
            let (anthStatus, anthData) = try await postJSON(
                "/v1/messages",
                body: [
                    "model": requestedModel,
                    "stream": true,
                    "temperature": 0,
                    "max_tokens": 24,
                    "thinking": ["type": "disabled"],
                    "messages": [["role": "user", "content": "Say hi in two words."]],
                ],
                extraHeaders: ["anthropic-version": "2023-06-01"]
            )
            let anthText = String(decoding: anthData, as: UTF8.self)
            #expect(anthStatus == 200, "Anthropic status=\(anthStatus) body=\(anthText)")
            #expect(anthText.contains("message_start"), "Anthropic missing message_start")
            #expect(anthText.contains("content_block_delta"), "Anthropic missing content_block_delta")
            #expect(anthText.contains("message_stop"), "Anthropic missing message_stop")

            // 4. Ollama POST /api/chat (NDJSON stream: true)
            let (ollamaStatus, ollamaData) = try await postJSON(
                "/api/chat",
                body: [
                    "model": requestedModel,
                    "stream": true,
                    "think": false,
                    "options": ["temperature": 0, "num_predict": 24],
                    "messages": [["role": "user", "content": "Reply with one short greeting."]],
                ]
            )
            let ollamaText = String(decoding: ollamaData, as: UTF8.self)
            #expect(ollamaStatus == 200, "Ollama status=\(ollamaStatus) body=\(ollamaText)")
            let ndjsonLines = ollamaText
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            #expect(!ndjsonLines.isEmpty)
            var ollamaJoinedContent = ""
            var sawDoneTrue = false
            for line in ndjsonLines {
                let obj = try #require(
                    JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                )
                if let msg = obj["message"] as? [String: Any], let c = msg["content"] as? String {
                    ollamaJoinedContent += c
                }
                if obj["done"] as? Bool == true {
                    sawDoneTrue = true
                }
            }
            #expect(!ollamaJoinedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(sawDoneTrue == true, "Ollama NDJSON missing final done: true")

            // 5. GET /health & GET /admin/cache-stats showing live TREX resident model & telemetry
            let (healthData, healthResp) = try await session.data(from: URL(string: "\(base)/health")!)
            let healthStatus = try #require((healthResp as? HTTPURLResponse)?.statusCode)
            #expect(healthStatus == 200)
            let healthObj = try #require(JSONSerialization.jsonObject(with: healthData) as? [String: Any])
            let healthTrex = try #require(healthObj["trex"] as? [String: Any])
            let healthResidents = try #require(healthTrex["resident_models"] as? [String])
            #expect(healthTrex["linked"] as? Bool == true)
            #expect(healthTrex["available"] as? Bool == true)
            #expect(!healthResidents.isEmpty, "Expected resident TREX model in /health")

            let (statsData, statsResp) = try await session.data(
                from: URL(string: "\(base)/admin/cache-stats")!
            )
            let statsStatus = try #require((statsResp as? HTTPURLResponse)?.statusCode)
            #expect(statsStatus == 200)
            let statsObj = try #require(JSONSerialization.jsonObject(with: statsData) as? [String: Any])
            let statsTrex = try #require(statsObj["trex"] as? [String: Any])
            let statsResidents = try #require(statsTrex["resident_models"] as? [String])
            let statsTopologies = statsTrex["cache_topologies"] as? [[String: Any]] ?? []
            #expect(!statsResidents.isEmpty, "Expected resident TREX model in /admin/cache-stats")
            #expect(!statsTopologies.isEmpty, "Expected cache_topologies in /admin/cache-stats")

            print(
                "[TREX-LIVE-RECEIPT][OsaurusServer] "
                    + "openai_sse=\(sseStatus) openai_json=\(jsonStatus) "
                    + "responses_sse=\(respStatus) anthropic_sse=\(anthStatus) "
                    + "ollama_ndjson=\(ollamaStatus) health=\(healthStatus) cache_stats=\(statsStatus) "
                    + "trexResidents=\(statsResidents) topologies=\(statsTopologies.count) "
                    + "openaiJsonContent=\(content.trimmingCharacters(in: .whitespacesAndNewlines).debugDescription) "
                    + "ollamaContent=\(ollamaJoinedContent.trimmingCharacters(in: .whitespacesAndNewlines).debugDescription)"
            )
        } catch {
            caughtError = error
        }

        // Always clean up server, model residency, global overrides, and temp directories
        session.invalidateAndCancel()
        await server.stop(gracefully: false)
        await ModelRuntime.shared.clearAll()
        await TrexTextBackend.shared.unloadAll()
        DirectoryPickerService.setProcessModelsDirectoryOverride(nil)
        ExternalModelLocator.testRootsOverride = prevExternalRoots
        ModelManager.scanLocalModelsOverrideForTests = prevLocalOverride
        ExternalModelLocator.invalidateInMemory()
        ModelManager.invalidateLocalModelsCache()
        ServerRuntimeSettingsStore.overrideDirectory = prevSettingsOverride
        ServerRuntimeSettingsStore.invalidateSnapshot()
        LocalRuntimeBackendStore.shared.save(prevBackendSettings)
        await lease.release()
        try? FileManager.default.removeItem(at: tempModelsRoot)
        try? FileManager.default.removeItem(at: tempCacheRoot)
        try? FileManager.default.removeItem(at: tempConfigDir)

        if let caughtError {
            throw caughtError
        }
        }
    }
    #endif
}
