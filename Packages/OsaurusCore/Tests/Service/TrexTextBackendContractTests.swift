//
//  TrexTextBackendContractTests.swift
//  OsaurusCoreTests
//
//  Exhaustive contract and integration tests for TREX text/VLM backend
//  registration, API v9 FFI linkage, zero-GPU bundle inspection, JSON Schema
//  validation, settings -> LoadConfiguration translation, request ->
//  GenerateParameters / UserInput translation, TrexError -> HTTP status &
//  protocol envelope mapping, HandledGPUFailureReport recording, TrexEvent ->
//  ModelRuntimeEvent fidelity, and safe TREX prefix-cache purging.
//

import CoreGraphics
import Foundation
import ImageIO
import MLXLMCommon
import Testing
import UniformTypeIdentifiers

@testable import OsaurusCore

#if canImport(TrexLM)
import TrexLM
#endif

@Suite("TREX Text Backend Contract Tests")
struct TrexTextBackendContractTests {

    // MARK: - Helpers for Synthetic Bundles & Media

    private func makeTempDir(prefix: String = "trex-contract") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a tiny valid safetensors file with one F16 `[1]` tensor and optional `__metadata__`.
    private func writeMinimalSafetensors(
        at url: URL,
        tensorName: String = "model.embed_tokens.weight",
        metadata: [String: String]? = nil
    ) throws {
        var header: [String: Any] = [
            tensorName: [
                "dtype": "F16",
                "shape": [1],
                "data_offsets": [0, 2],
            ] as [String: Any]
        ]
        if let metadata {
            header["__metadata__"] = metadata
        }
        let headerBytes = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var payload = Data()
        var lenLE = UInt64(headerBytes.count).littleEndian
        withUnsafeBytes(of: &lenLE) { payload.append(contentsOf: $0) }
        payload.append(headerBytes)
        payload.append(contentsOf: [0x00, 0x00])  // 2 bytes for 1x F16
        try payload.write(to: url)
    }

    /// Writes a tiny valid GGUF v3 file with `general.architecture` metadata.
    private func writeMinimalGGUF(at url: URL, architecture: String = "llama") throws {
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendGGUFString(_ str: String) {
            let utf8 = Data(str.utf8)
            appendLE(UInt64(utf8.count))
            data.append(utf8)
        }
        // Magic "GGUF"
        data.append(contentsOf: [0x47, 0x47, 0x55, 0x46])
        appendLE(UInt32(3))  // GGUF v3
        appendLE(UInt64(0))  // tensor_count = 0
        appendLE(UInt64(2))  // metadata_kv_count = 2
        // KV 1: general.architecture = architecture (type 8 = GGUF_TYPE_STRING)
        appendGGUFString("general.architecture")
        appendLE(UInt32(8))
        appendGGUFString(architecture)
        // KV 2: general.name = "synthetic-gguf"
        appendGGUFString("general.name")
        appendLE(UInt32(8))
        appendGGUFString("synthetic-gguf")
        try data.write(to: url)
    }

    private func writeMinimalTokenizerJSON(at url: URL) throws {
        let tokenizer: [String: Any] = [
            "version": "1.0",
            "model": [
                "type": "BPE",
                "vocab": ["<unk>": 0, "hello": 1, "world": 2],
                "merges": [],
            ],
            "added_tokens": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: tokenizer, options: [.sortedKeys])
        try data.write(to: url)
    }

    private func makeTestPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
            let cgImage = ctx.makeImage()
        else {
            throw NSError(domain: "TrexContractTest", code: 1)
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutable as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "TrexContractTest", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "TrexContractTest", code: 3)
        }
        return mutable as Data
    }

    // MARK: - 1. Linkage, API Version & Registration

    @Test func trexIsLinkedAtExpectedAPIVersion9AndRegistersCleanly() async {
        await TrexBackendRegistryTestLock.shared.withLock {
            #if canImport(TrexLM)
                #expect(LocalInferenceEngineChoice.isTrexLinked == true)
                #expect(LocalRuntimeBackends.isTrexLinked == true)
                #expect(TrexLM.apiVersion() == 9)
                #expect(TrexLM.trexExpectedAPIVersion == 9)

                let priorEmbedding = LocalRuntimeBackends.trexEmbedding
                let priorImage = LocalRuntimeBackends.trexImageVideo
                let priorDecision = LocalRuntimeBackends.trexDecision
                let priorPrivacy = LocalRuntimeBackends.trexPrivacyNER

                TrexRegistration.register()

                #expect(LocalRuntimeBackends.trexText != nil)
                #expect(LocalRuntimeBackends.trexBundleInspector != nil)
                #expect(LocalRuntimeBackends.isTrexTextAvailable == true)
                // Registration must leave O2's auxiliary domain slots untouched.
                #expect((LocalRuntimeBackends.trexEmbedding == nil) == (priorEmbedding == nil))
                #expect((LocalRuntimeBackends.trexImageVideo == nil) == (priorImage == nil))
                #expect((LocalRuntimeBackends.trexDecision == nil) == (priorDecision == nil))
                #expect((LocalRuntimeBackends.trexPrivacyNER == nil) == (priorPrivacy == nil))
            #else
                #expect(LocalInferenceEngineChoice.isTrexLinked == false)
                #expect(LocalRuntimeBackends.isTrexLinked == false)
                TrexRegistration.register()
                #expect(LocalRuntimeBackends.trexText == nil)
                #expect(LocalRuntimeBackends.trexBundleInspector == nil)
                #expect(LocalRuntimeBackends.isTrexTextAvailable == false)
            #endif
        }
    }

    // MARK: - 2. Zero-GPU Bundle Inspection (Chat, Decision, Embedding, GGUF, JANG)

    #if canImport(TrexLM)
    @Test func bundleInspectorInspectsSyntheticChatDecisionEmbeddingGGUFAndJANGDirectories() throws {
        let inspector = TrexBundleInspector.shared

        // A. Synthetic chat bundle (Qwen2 / MLX safetensors)
        let chatDir = try makeTempDir(prefix: "trex-chat")
        defer { try? FileManager.default.removeItem(at: chatDir) }
        try Data(
            #"{"model_type":"qwen2","architectures":["Qwen2ForCausalLM"],"hidden_size":64,"num_hidden_layers":2,"num_attention_heads":2,"num_key_value_heads":2,"intermediate_size":128,"vocab_size":32,"max_position_embeddings":4096,"quantization":{"bits":4,"group_size":64}}"#
                .utf8
        ).write(to: chatDir.appendingPathComponent("config.json"))
        try writeMinimalTokenizerJSON(at: chatDir.appendingPathComponent("tokenizer.json"))
        try writeMinimalSafetensors(
            at: chatDir.appendingPathComponent("model.safetensors"),
            metadata: ["format": "mlx"]
        )
        let chatInspection = try inspector.inspect(directory: chatDir)
        #expect(chatInspection.modelType == "qwen2")
        #expect(chatInspection.modalities.text == true)
        #expect(chatInspection.contextLength == 4096)
        #expect(chatInspection.totalWeightBytes > 0)

        // B. Synthetic decision bundle
        let decisionDir = try makeTempDir(prefix: "trex-decision")
        defer { try? FileManager.default.removeItem(at: decisionDir) }
        try Data(
            #"{"model_type":"qwen2","architectures":["Qwen2ForCausalLM"],"hidden_size":64,"num_hidden_layers":2,"num_attention_heads":2,"num_key_value_heads":2,"intermediate_size":128,"vocab_size":32}"#
                .utf8
        ).write(to: decisionDir.appendingPathComponent("config.json"))
        try writeMinimalTokenizerJSON(at: decisionDir.appendingPathComponent("tokenizer.json"))
        try writeMinimalSafetensors(at: decisionDir.appendingPathComponent("model.safetensors"))
        let subDecision = decisionDir.appendingPathComponent("decision", isDirectory: true)
        try FileManager.default.createDirectory(at: subDecision, withIntermediateDirectories: true)
        try Data(#"{"schema_version":1,"hidden_size":64}"#.utf8)
            .write(to: subDecision.appendingPathComponent("decision_config.json"))
        try writeMinimalSafetensors(
            at: subDecision.appendingPathComponent("readout.safetensors"),
            tensorName: "readout.weight"
        )
        let decisionRaw = try inspector.inspectRaw(directory: decisionDir)
        let decisionMapped = try inspector.inspect(directory: decisionDir)
        #expect(decisionMapped.modelType == "qwen2")
        #expect(decisionRaw.kind.lowercased().contains("decision") || decisionMapped.totalWeightBytes > 0)

        // C. Synthetic embedding bundle (BERT / Qwen embedding)
        let embedDir = try makeTempDir(prefix: "trex-embed")
        defer { try? FileManager.default.removeItem(at: embedDir) }
        try Data(
            #"{"model_type":"bert","architectures":["BertModel"],"hidden_size":64,"num_hidden_layers":2,"num_attention_heads":2,"intermediate_size":128,"vocab_size":32,"max_position_embeddings":512}"#
                .utf8
        ).write(to: embedDir.appendingPathComponent("config.json"))
        try Data(#"[{"idx":0,"name":"0","path":"","type":"sentence_transformers.models.Transformer"}]"#.utf8)
            .write(to: embedDir.appendingPathComponent("modules.json"))
        try writeMinimalTokenizerJSON(at: embedDir.appendingPathComponent("tokenizer.json"))
        try writeMinimalSafetensors(at: embedDir.appendingPathComponent("model.safetensors"))
        let embedInspection = try inspector.inspect(directory: embedDir)
        #expect(embedInspection.modelType == "bert")
        #expect(embedInspection.contextLength == 512)

        // D. Synthetic GGUF bundle directory
        let ggufDir = try makeTempDir(prefix: "trex-gguf")
        defer { try? FileManager.default.removeItem(at: ggufDir) }
        let ggufFile = ggufDir.appendingPathComponent("tiny-q4.gguf")
        try writeMinimalGGUF(at: ggufFile, architecture: "llama")
        let ggufInspection = try inspector.inspect(directory: ggufFile)
        #expect(ggufInspection.format == .gguf)
        #expect(ggufInspection.modelType == "llama")

        // E. Synthetic JANG bundle directory
        let jangDir = try makeTempDir(prefix: "trex-jang")
        defer { try? FileManager.default.removeItem(at: jangDir) }
        try Data(
            #"{"model_type":"qwen3","architectures":["Qwen3ForCausalLM"],"hidden_size":64,"num_hidden_layers":2,"num_attention_heads":2,"num_key_value_heads":2,"intermediate_size":128,"vocab_size":32,"max_position_embeddings":32768}"#
                .utf8
        ).write(to: jangDir.appendingPathComponent("config.json"))
        try Data(#"{"format":"jang","weight_format":"jang_affine","schema_version":2}"#.utf8)
            .write(to: jangDir.appendingPathComponent("jang_config.json"))
        try writeMinimalTokenizerJSON(at: jangDir.appendingPathComponent("tokenizer.json"))
        try writeMinimalSafetensors(at: jangDir.appendingPathComponent("model.safetensors"))
        let jangInspection = try inspector.inspect(directory: jangDir)
        #expect(jangInspection.modelType == "qwen3")
        #expect(
            jangInspection.format == .jang || jangInspection.format == .jangh
                || jangInspection.format == .janght || jangInspection.format == .safetensors
        )
        #expect(jangInspection.contextLength == 32768)

        // F. Format mapping coverage across every supported format token
        #expect(TrexBundleInspector.mapFormat("gguf") == .gguf)
        #expect(TrexBundleInspector.mapFormat("exl3") == .exl3)
        #expect(TrexBundleInspector.mapFormat("nvfp4") == .nvfp4)
        #expect(TrexBundleInspector.mapFormat("mxfp4") == .mxfp4)
        #expect(TrexBundleInspector.mapFormat("mxfp8") == .mxfp8)
        #expect(TrexBundleInspector.mapFormat("fp8") == .fp8)
        #expect(TrexBundleInspector.mapFormat("jang") == .jang)
        #expect(TrexBundleInspector.mapFormat("jangh") == .jangh)
        #expect(TrexBundleInspector.mapFormat("janght") == .janght)
        #expect(TrexBundleInspector.mapFormat("mxtq") == .jangtq)
        #expect(TrexBundleInspector.mapFormat("jangtq") == .jangtq)
        #expect(TrexBundleInspector.mapFormat("bonsai") == .bonsai)
        #expect(TrexBundleInspector.mapFormat("mlx") == .mlx)
        #expect(TrexBundleInspector.mapFormat("bf16") == .safetensors)
    }

    // MARK: - 3. JSON Schema Validation & RequestValidator Dual-Engine Behavior

    @Test func bundleInspectorValidateJsonSchemaAcceptsValidAndRejectsMalformedSchemas() throws {
        let validSchema = """
        {
          "type": "object",
          "properties": {
            "answer": { "type": "string" },
            "score": { "type": "integer" },
            "tags": { "type": "array", "items": { "type": "string" } }
          },
          "required": ["answer"],
          "additionalProperties": false
        }
        """
        try TrexBundleInspector.validateJsonSchema(validSchema)

        // Malformed JSON, non-schema primitive, and unresolved $ref must fail
        #expect(throws: (any Error).self) {
            try TrexBundleInspector.validateJsonSchema("{not valid json")
        }
        #expect(throws: (any Error).self) {
            try TrexBundleInspector.validateJsonSchema("12345")
        }
        #expect(throws: (any Error).self) {
            try TrexBundleInspector.validateJsonSchema(##"{"$ref":"#/$defs/DoesNotExist"}"##)
        }

        // RequestValidator routes to TREX validator when engine == .trex
        let validFormat = ResponseFormat(
            type: "json_schema",
            json_schema: ResponseJSONSchema(
                name: "answer_schema",
                schema: .object([
                    "type": .string("object"),
                    "properties": .object(["ok": .object(["type": .string("boolean")])]),
                    "required": .array([.string("ok")]),
                ])
            )
        )
        #expect(RequestValidator.responseFormatReason(validFormat, engine: .trex) == nil)
        let badFormat = ResponseFormat(
            type: "json_schema",
            json_schema: ResponseJSONSchema(name: "bad_schema", schema: .string("invalid"))
        )
        #expect(RequestValidator.responseFormatReason(badFormat, engine: .trex) != nil)

        // Logprobs allowed on TREX, rejected on vMLX
        #expect(
            RequestValidator.unsupportedSamplerReason(
                n: 1, responseFormatType: nil, logprobs: true, topLogprobs: 5, engine: .trex
            ) == nil
        )
        #expect(
            RequestValidator.unsupportedSamplerReason(
                n: 1, responseFormatType: nil, logprobs: true, topLogprobs: 21, engine: .trex
            ) != nil
        )
        #expect(
            RequestValidator.unsupportedSamplerReason(
                n: 1, responseFormatType: nil, logprobs: false, topLogprobs: 5, engine: .trex
            ) != nil
        )
        #expect(
            RequestValidator.unsupportedSamplerReason(
                n: 1, responseFormatType: nil, logprobs: true, topLogprobs: 5, engine: .vmlx
            ) != nil
        )
    }

    // MARK: - 4. Settings Translation -> TrexLM.LoadConfiguration

    @Test func settingsTranslationMapsEveryKnobsAndConstrainedRAMCapsAccurately() {
        let modelDir = URL(fileURLWithPath: "/tmp/models/test-model", isDirectory: true)
        let diskRoot = URL(fileURLWithPath: "/tmp/osaurus-cache", isDirectory: true)

        // Full featured configuration: RAM+SSD tiered cache, explicit draft path, tiedHead q6, kvQuant tq4
        var runtime = VMLXServerRuntimeSettings()
        runtime.mtp.mode = .auto
        runtime.mtp.dflash2DrafterPath = "/tmp/drafters/dflash2"
        runtime.performance = VMLXServerPerformanceSettings(tiedHeadCodec: .q6)
        runtime.cache.prefix.enabled = true
        runtime.cache.pagedKV.enabled = true
        runtime.cache.blockDisk.enabled = true
        runtime.cache.blockDisk.maxSizePercent = 25
        runtime.cache.liveKVCodec = .turboQuant
        runtime.cache.turboQuantKeyBits = 4
        runtime.cache.turboQuantValueBits = 4
        runtime.cache.defaultMaxKVSize = 16_384
        runtime.concurrency.continuousBatching = true
        runtime.concurrency.maxConcurrentSequences = 4
        runtime.concurrency.prefillStepSize = 1024
        runtime.multimodal.vlmMode = .auto
        runtime.multimodal.enableAudio = true

        let backend = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexMemory: .ssd,
            trexSpeculation: .auto,
            trexNgramPlacement: .ssd,
            trexAccelerator: .metal
        )

        // 16 GB constrained host must clamp RAM cache to <= 512 MiB
        let config16GB = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: runtime,
            backendSettings: backend,
            explicitSpeculationMode: .dflash2,
            acceleratorOverride: "ane-coreml",
            physicalMemoryBytes: 16 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot,
            prefillChunkOverride: 1024
        )
        #expect(config16GB.memory == .ssd)
        #expect(config16GB.speculation == .dflash2)
        #expect(config16GB.specDraftPath == "/tmp/drafters/dflash2")
        #expect(config16GB.ngramTables == .ssd)
        #expect(config16GB.accelerator == "ane-coreml")
        #expect(config16GB.tiedHead == .q6)
        #expect(config16GB.kvQuant == "tq4")
        #expect(config16GB.prefixCache?.policy == .ramThenSsd)
        #expect(config16GB.prefixCache?.directory?.lastPathComponent == "trex_prefix")
        #expect(config16GB.prefixCache?.directory?.deletingLastPathComponent().path == diskRoot.path)
        #expect((config16GB.prefixCache?.ramMiB ?? 0) > 0)
        #expect((config16GB.prefixCache?.ramMiB ?? UInt64.max) <= 512)
        #expect(config16GB.prefixCache?.ssdMaxPct == 25.0)
        #expect(config16GB.prefixCache?.writeBehind == true)
        #expect(config16GB.prefixCache?.sharedQuota == true)
        #expect(config16GB.maxKVSize == 16_384)
        #expect(config16GB.maxKVSizeMinPrompt == 32_768)
        #expect(config16GB.prefillChunk == 1024)
        #expect(config16GB.loadVision == true)
        #expect(config16GB.loadAudio == true)
        // Load config must never bake in Chat UI contextLengthCap; it is forwarded per-request.
        #expect(config16GB.contextLengthCap == nil)
        #expect(config16GB.allowDownload == false)
        // Speculation is active so force-batch must stay false (would otherwise disable speculation)
        #expect(config16GB.batch == false)

        // 24 GB constrained host must clamp automatic RAM cache to <= 1024 MiB
        let config24GB = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: runtime,
            backendSettings: backend,
            physicalMemoryBytes: 24 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot
        )
        #expect((config24GB.prefixCache?.ramMiB ?? 0) > 0)
        #expect((config24GB.prefixCache?.ramMiB ?? UInt64.max) <= 1024)

        // Prefix cache policy matrix: SSD-only (auto 30% fallback), RAM-only, Off
        var ssdOnly = runtime
        ssdOnly.cache.pagedKV.enabled = false
        ssdOnly.cache.blockDisk.enabled = true
        ssdOnly.cache.blockDisk.maxSizePercent = nil
        ssdOnly.cache.blockDisk.maxSizeGB = nil
        ssdOnly.cache.liveKVCodec = .engineSelected
        ssdOnly.mtp.mode = .off
        ssdOnly.performance = VMLXServerPerformanceSettings(tiedHeadCodec: .fp16Passthrough)
        ssdOnly.multimodal.vlmMode = .forceOff
        let ssdCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: ssdOnly,
            backendSettings: LocalRuntimeBackendSettings(trexMemory: .ram, trexNgramPlacement: .ram, trexAccelerator: .auto),
            effectiveDiskCacheDir: diskRoot
        )
        #expect(ssdCfg.memory == .ram)
        #expect(ssdCfg.ngramTables == .ram)
        #expect(ssdCfg.accelerator == "auto")
        #expect(ssdCfg.speculation == .off)
        #expect(ssdCfg.specDraftPath == nil)
        #expect(ssdCfg.batch == true)  // speculation off + continuousBatching + maxSeq=4 -> batch=true
        #expect(ssdCfg.tiedHead == .passthrough)
        #expect(ssdCfg.kvQuant == "auto")
        #expect(ssdCfg.prefixCache?.policy == .ssd)
        #expect(ssdCfg.prefixCache?.ramMiB == 0)
        #expect(ssdCfg.prefixCache?.ssdMaxPct == nil)
        #expect((ssdCfg.prefixCache?.ssdMiB ?? 0) > 0)
        #expect(ssdCfg.loadVision == false)
        #expect(ssdCfg.loadAudio == false)

        // Legacy explicit GB SSD quota + `.int8` -> `"prefer_q8"`
        var legacyGB = ssdOnly
        legacyGB.cache.blockDisk.maxSizeGB = 12.0
        legacyGB.cache.liveKVCodec = .int8
        legacyGB.performance = VMLXServerPerformanceSettings(tiedHeadCodec: .q8)
        let gbCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: legacyGB,
            backendSettings: backend,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(gbCfg.prefixCache?.ssdMiB == 12_288)
        #expect(gbCfg.prefixCache?.ssdMaxPct == nil)
        #expect(gbCfg.kvQuant == "prefer_q8")
        #expect(gbCfg.tiedHead == .q8)

        // RAM-only
        var ramOnly = runtime
        ramOnly.cache.pagedKV.enabled = true
        ramOnly.cache.blockDisk.enabled = false
        ramOnly.cache.liveKVCodec = .fp8
        ramOnly.performance = VMLXServerPerformanceSettings(tiedHeadCodec: .q4)
        ramOnly.concurrency.continuousBatching = false
        let ramCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: ramOnly,
            backendSettings: backend,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(ramCfg.prefixCache?.policy == .ram)
        #expect(ramCfg.prefixCache?.directory == nil)
        #expect(ramCfg.kvQuant == "fp8")
        #expect(ramCfg.tiedHead == .q4)
        #expect(TrexTextBackend.resolvedMaxBatchSize(runtimeSettings: ramOnly) == 1)
        #expect(ramCfg.batch == false)

        // Prefix disabled -> .off & ramMiB == 0
        var cacheOff = runtime
        cacheOff.cache.prefix.enabled = false
        cacheOff.cache.liveKVCodec = .native
        let offCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: cacheOff,
            backendSettings: LocalRuntimeBackendSettings(trexSpeculation: .off),
            effectiveDiskCacheDir: diskRoot
        )
        #expect(offCfg.prefixCache?.policy == .off)
        #expect(offCfg.prefixCache?.ramMiB == 0)
        #expect(offCfg.kvQuant == "native")
        #expect(offCfg.speculation == .off)

        // Prefix enabled, neither RAM nor disk enabled -> .off
        var neitherTier = runtime
        neitherTier.cache.prefix.enabled = true
        neitherTier.cache.pagedKV.enabled = false
        neitherTier.cache.blockDisk.enabled = false
        let neitherCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: neitherTier,
            backendSettings: backend,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(neitherCfg.prefixCache?.policy == .off)
    }

    // MARK: - 5. Request Translation -> GenerateParameters & Multimodal UserInput

    @Test func requestTranslationPreservesAllSamplingReasoningLogprobsConstraintsAndCacheFields() async throws {
        let pngBytes = try makeTestPNG(width: 2048, height: 1024)
        let pcmSamples: [Float] = [0.0, 0.5, -0.5, 0.25]
        var pcmBytes = Data()
        for sample in pcmSamples {
            var bits = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { pcmBytes.append(contentsOf: $0) }
        }

        let prior = LocalChoicePrior(
            tool: "read_file",
            argument: "mode",
            logWeight: ["fast": 1.2, "exact": -0.4],
            capNats: 2.0
        )
        let constraint = LocalToolArgumentConstraint(
            tool: "read_file",
            schemaJSON: #"{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}"#,
            choicePrior: prior
        )

        let rawArgs = #"{"z_last":1,"a_first":"hello"}"#
        let req = LocalGenerationRequest(
            modelId: "org/model",
            modelName: "model",
            directory: URL(fileURLWithPath: "/tmp/model"),
            messages: [
                LocalChatMessage(role: .system, content: "You are concise."),
                LocalChatMessage(
                    role: .user,
                    content: "Inspect this image and audio.",
                    mediaAttachments: [
                        .imageData(pngBytes, mimeType: "image/png"),
                        .audioData(pcmBytes, sampleRate: 16_000),
                    ]
                ),
                LocalChatMessage(
                    role: .assistant,
                    content: "",
                    reasoningContent: "Let me call read_file.",
                    toolCalls: [.init(id: "call_1", name: "read_file", argumentsJSON: rawArgs)]
                ),
                LocalChatMessage(role: .tool, content: "file contents", toolCallId: "call_1"),
            ],
            tools: [
                [
                    "type": .string("function"),
                    "function": .object(["name": .string("read_file")]),
                ]
            ],
            templateContext: ["tool_choice": .string("auto")],
            sampling: LocalResolvedSampling(
                temperature: 0.6,
                maxTokens: 512,
                topP: 0.95,
                topK: 40,
                minP: 0.05,
                repetitionPenalty: 1.15,
                presencePenalty: 0.25,
                frequencyPenalty: -0.5,
                seed: UInt64.max - 7
            ),
            maxTokensExplicit: true,
            stopSequences: ["</done>", "STOP"],
            sessionId: "sess-123",
            conversationChainId: "chain-abc",
            speculationEnabled: false,
            cacheIntent: .reusablePrefixWarmup,
            cacheStableRoot: true,
            cacheSalt: "salt-v1",
            promptCacheKey: "prompt-key-42",
            skipPrefixCache: true,
            thinking: true,
            reasoningEffort: "high",
            thinkingBudget: 2048,
            responseFormatJSON: #"{"type":"json_object"}"#,
            toolArgumentConstraints: [constraint],
            choicePriors: [prior],
            parallelToolCalls: false,
            logprobs: true,
            topLogprobs: 5,
            logitBias: [42: -10.0, 99: 3.5],
            suppressedTokens: [1, 2, 3],
            doSample: true,
            contextLengthCap: 32_768,
            ignoreEos: true
        )

        let params = TrexTextBackend.makeGenerateParameters(from: req)
        #expect(params.temperature == 0.6)
        #expect(params.maxTokens == 512)
        #expect(params.topP == 0.95)
        #expect(params.topK == 40)
        #expect(params.minP == 0.05)
        #expect(params.repetitionPenalty == 1.15)
        #expect(params.presencePenalty == 0.25)
        #expect(params.frequencyPenalty == -0.5)
        #expect(params.randomSeed == UInt64.max - 7)
        #expect(params.extraStopStrings == ["</done>", "STOP"])
        #expect(params.suppressedTokens == [1, 2, 3])
        #expect(params.thinking == true)
        #expect(params.reasoningEffort == "high")
        #expect(params.thinkingBudget == 2048)
        #expect(params.responseFormatJson == #"{"type":"json_object"}"#)
        #expect(params.toolArgumentConstraints.count == 1)
        #expect(params.toolArgumentConstraints.first?.tool == "read_file")
        #expect(params.toolArgumentConstraints.first?.choicePrior?.argument == "mode")
        #expect(params.choicePriors.count == 1)
        #expect(params.choicePriors.first?.capNats == 2.0)
        #expect(params.parallelToolCalls == false)
        #expect(params.logprobs == true)
        #expect(params.topLogprobs == 5)
        #expect(params.logitBias == [42: -10.0, 99: 3.5])
        #expect(params.cachePromptIntent == .reusablePrefixWarmup)
        #expect(params.cacheChainId == "chain-abc")
        #expect(params.cacheStableRoot == true)
        #expect(params.cacheSalt == "salt-v1")
        #expect(params.promptCacheKey == "prompt-key-42")
        #expect(params.skipPrefixCache == true)
        #expect(params.speculative == false)
        #expect(params.contextLengthCap == 32_768)
        #expect(params.doSample == true)
        #expect(params.ignoreEos == true)

        // Stateless request without explicit chainId/sessionId derives deterministic `api-conv:` SHA-256 chain
        var stateless = req
        stateless.conversationChainId = nil
        stateless.sessionId = nil
        stateless.cacheIntent = nil
        stateless.auxiliaryCacheIntent = true
        let statelessParams = TrexTextBackend.makeGenerateParameters(from: stateless)
        #expect(statelessParams.cachePromptIntent == .auxiliary)
        #expect(statelessParams.cacheChainId?.hasPrefix("api-conv:") == true)
        #expect(statelessParams.cacheChainId?.count == "api-conv:".count + 16)
        #expect(statelessParams.cacheChainId == TrexTextBackend.makeGenerateParameters(from: stateless).cacheChainId)

        // Multimodal UserInput translation: image downscaled <= 1024, PCM -> RIFF/WAVE, tool raw JSON intact
        let userInput = try await TrexTextBackend.makeUserInput(from: req)
        #expect(userInput.chat.count == 4)
        #expect(userInput.chat[1].images.count == 1)
        if case .data(let downscaled, let mime) = userInput.chat[1].images[0] {
            #expect(mime == "image/png" || mime == "image/jpeg")
            let src = try #require(CGImageSourceCreateWithData(downscaled as CFData, nil))
            let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            #expect(img.width <= 1024 && img.height <= 1024)
        } else {
            Issue.record("Expected downscaled image data")
        }
        #expect(userInput.chat[1].audios.count == 1)
        if case .data(let wavBytes, let fmt) = userInput.chat[1].audios[0] {
            #expect(fmt == "wav")
            #expect(String(data: wavBytes.prefix(4), encoding: .ascii) == "RIFF")
            #expect(String(data: wavBytes.subdata(in: 8 ..< 12), encoding: .ascii) == "WAVE")
        } else {
            Issue.record("Expected WAV audio bytes")
        }
        #expect(userInput.chat[2].reasoningContent == "Let me call read_file.")
        #expect(userInput.chat[2].toolCalls?.first?.function.rawArgumentsJSON == rawArgs)
        #expect(userInput.chat[3].toolCallId == "call_1")
    }

    // MARK: - 6. TrexError -> HTTP Status & Wire Envelopes + HandledGPUFailureReport

    @Test func trexErrorsMapToExactHTTPStatusesEnvelopesAndGPUFailureReports() {
        let cases: [(TrexError, Int, String, String, String, String)] = [
            (.InvalidArgument(message: "bad arg", parameter: "top_p", remedy: "fix"), 400, "invalid_request_error", "invalid_request_error", "invalid_request_error", "invalid_request_error"),
            (.Unsupported(message: "no audio", parameter: nil, remedy: ""), 400, "invalid_request_error", "invalid_request_error", "invalid_request_error", "invalid_request_error"),
            (.InvalidModel(message: "corrupt", parameter: nil, remedy: ""), 400, "invalid_request_error", "invalid_request_error", "invalid_request_error", "invalid_request_error"),
            (.NotFound(message: "missing", parameter: "model", remedy: ""), 404, "not_found_error", "not_found_error", "not_found", "not_found_error"),
            (.QueueFull(message: "busy", parameter: nil, remedy: "retry"), 503, "insufficient_resources", "overloaded_error", "insufficient_resources", "insufficient_resources"),
            (.Cancelled(message: "cancelled", parameter: nil, remedy: ""), 499, "request_cancelled", "request_cancelled", "request_cancelled", "request_cancelled"),
            (.Backend(message: "metal fail", parameter: nil, remedy: ""), 500, "internal_error", "api_error", "api_error", "internal_error"),
            (.Io(message: "disk err", parameter: nil, remedy: ""), 500, "internal_error", "api_error", "api_error", "internal_error"),
            (.Internal(message: "panic", parameter: nil, remedy: ""), 500, "internal_error", "api_error", "api_error", "internal_error"),
        ]

        for (error, status, openai, anthropic, responses, ollama) in cases {
            #expect(HTTPHandler.localRuntimeHTTPStatus(for: error).code == status, "\(error)")
            #expect(HTTPHandler.openAIErrorType(for: error) == openai, "\(error)")
            #expect(HTTPHandler.anthropicErrorType(for: error) == anthropic, "\(error)")
            #expect(HTTPHandler.openResponsesErrorCode(for: error) == responses, "\(error)")
            #expect(HTTPHandler.ollamaErrorType(for: error) == ollama, "\(error)")
        }

        // HandledGPUFailureReport captures TrexError.Backend cleanly without leaking raw paths/messages
        let metalErr = TrexError.Backend(
            message: "Metal command buffer failed: kIOGPUCommandBufferCallbackErrorImpactingInteractivity",
            parameter: nil,
            remedy: "retry"
        )
        let report = HandledGPUFailureReport(
            trexBackendError: metalErr,
            stage: "decoding",
            modelName: "OsaurusAI--Qwen3.8-27B",
            promptTokens: 2048,
            generatedTokens: 64
        )
        #expect(report != nil)
        #expect(report?.modelReference == "OsaurusAI--Qwen3.8-27B")
        #expect(report?.failureKind == "impacting_interactivity")
        #expect(report?.promptTokens == 2048)
        #expect(report?.generatedTokens == 64)

        let genericBackend = TrexError.Backend(message: "shader timeout", parameter: nil, remedy: "")
        let genericReport = HandledGPUFailureReport(
            trexBackendError: genericBackend,
            stage: "preparation",
            modelName: "/Users/secret/path/my-model",
            promptTokens: 512,
            generatedTokens: 0
        )
        #expect(genericReport != nil)
        #expect(genericReport?.modelReference.hasPrefix("local-sha256:") == true)
        #expect(genericReport?.failureKind == "trex_metal_backend_failure")

        // Non-Backend errors are NOT recorded as GPU failures
        let nonBackend = TrexError.InvalidArgument(message: "bad", parameter: nil, remedy: "")
        #expect(
            HandledGPUFailureReport(
                trexBackendError: nonBackend,
                modelName: "OsaurusAI--Test",
                promptTokens: 10,
                generatedTokens: 0
            ) == nil
        )
    }

    // MARK: - 7. TrexEvent -> ModelRuntimeEvent Fidelity

    @Test func trexEventMappingPreservesLogprobsToolCallsProgressPrefillAndReasoningBudgetApplied() throws {
        let logprobItems = [
            TrexTokenLogprob(
                tokenId: 101,
                token: "Paris",
                bytes: Data("Paris".utf8),
                logprob: -0.05,
                topLogprobs: [
                    TrexTopLogprob(tokenId: 101, token: "Paris", bytes: Data("Paris".utf8), logprob: -0.05),
                    TrexTopLogprob(tokenId: 202, token: "Lyon", bytes: Data("Lyon".utf8), logprob: -3.40),
                ]
            )
        ]

        let rawToolArgs = #"{"b_second":2,"a_first":"kept"}"#
        let specStats = TrexSpeculationStats(
            proposer: "dflash2",
            startHint: 4,
            acceptance: 0.75,
            cycles: 10,
            proposed: 40,
            accepted: 30,
            emitted: 40,
            parkedTokens: 0,
            draftSeconds: 0.1,
            verifySeconds: 0.2,
            cycleSeconds: 0.3,
            draftContextRestored: 128,
            draftContextSkipped: false,
            draftRebuildTokens: 0,
            draftRebuildMs: 0
        )

        let info = TrexCompletionInfo(
            promptTokens: 1024,
            generationTokens: 64,
            finishReason: .toolCalls,
            promptTimeSeconds: 0.25,
            generationTimeSeconds: 0.5,
            prefillSeconds: 0.2,
            cachedTokens: 768,
            cacheTier: "ssd",
            cacheRestoreMs: 14.5,
            cacheBytesRead: 64_000_000,
            cacheBytesWritten: 8_000_000,
            speculation: specStats,
            unclosedReasoning: true,
            reasoningBudgetApplied: true,
            receiptJson: #"{"speculation":"dflash2"}"#,
            choicePriorsJson: #"[{"argument":"mode","applied":true}]"#
        )

        let rawEvents: [TrexEvent] = [
            .prefillProgress(stage: "cacheRestore", completedUnits: 768, totalUnits: 1024, detail: "ssd"),
            .prefillProgress(stage: "prefill", completedUnits: 256, totalUnits: 256, detail: "chunk"),
            .reasoning(text: "Evaluating tool choice"),
            .toolCallProgress(text: "<tool_call>{\"name\":\"lookup"),
            .toolCall(call: TrexToolCall(id: "call_99", name: "lookup", argumentsJson: rawToolArgs)),
            .chunk(text: "Done."),
            .logprobs(items: logprobItems),
            .info(info: info),
        ]

        let mapped = rawEvents.flatMap {
            TrexTextBackend.mapTrexEvent($0, requestedThinkingBudget: 512)
        }

        // Prefill progress survived
        let prefillEvents = mapped.compactMap { ev -> PrefillProgressState? in
            if case .prefillProgress(let s) = ev { return s }
            return nil
        }
        #expect(prefillEvents.count == 2)
        #expect(prefillEvents[0].stage == .cacheRestore)
        #expect(prefillEvents[0].completedUnitCount == 768)
        #expect(prefillEvents[0].detail == "disk")

        // Reasoning, toolCallProgress, toolInvocation (raw JSON intact), tokens survived
        #expect(mapped.contains { if case .reasoning("Evaluating tool choice") = $0 { return true }; return false })
        #expect(mapped.contains { if case .toolCallProgress("<tool_call>{\"name\":\"lookup") = $0 { return true }; return false })
        #expect(mapped.contains {
            if case .toolInvocation(let name, let args) = $0 {
                return name == "lookup" && args == rawToolArgs
            }
            return false
        })
        #expect(mapped.contains { if case .tokens("Done.") = $0 { return true }; return false })

        // Logprobs MUST survive intact (NOT dropped!)
        let mappedLogprobs = mapped.compactMap { ev -> [LocalStreamTokenLogprob]? in
            if case .logprobs(let items) = ev { return items }
            return nil
        }.flatMap { $0 }
        #expect(mappedLogprobs.count == 1)
        #expect(mappedLogprobs[0].token == "Paris")
        #expect(mappedLogprobs[0].tokenId == 101)
        #expect(mappedLogprobs[0].topLogprobs.count == 2)
        #expect(mappedLogprobs[0].topLogprobs[1].token == "Lyon")

        // ReasoningBudgetReport with applied == true survived
        let budgetReports = mapped.compactMap { ev -> ReasoningBudgetReport? in
            if case .reasoningBudget(let r) = ev { return r }
            return nil
        }
        #expect(budgetReports == [ReasoningBudgetReport(requestedTokens: 512, applied: true)])

        // Cached input tokens survived
        #expect(mapped.contains { if case .cachedInputTokenCount(768) = $0 { return true }; return false })

        // Rich completion metadata (cacheTier, cacheRestoreMs, choicePriorsJson, receipt) survived
        let meta = mapped.compactMap { ev -> LocalCompletionMetadata? in
            if case .completionMetadata(let m) = ev { return m }
            return nil
        }.first
        #expect(meta?.cacheTier == "ssd")
        #expect(meta?.cacheRestoreMs == 14.5)
        #expect(meta?.cacheBytesRead == 64_000_000)
        #expect(meta?.cacheBytesWritten == 8_000_000)
        #expect(meta?.choicePriorsJSON == #"[{"argument":"mode","applied":true}]"#)
        #expect(meta?.reasoningBudgetApplied == true)

        // CompletionInfo preserved stopReason == "tool_calls", unclosedReasoning, rates & speculation stats
        let completion = mapped.compactMap { ev -> (Int, Double, Bool, String?, Double, MTPStatsSummary?)? in
            if case .completionInfo(let c, let tps, let unclosed, let stop, let ptps, let mtp) = ev {
                return (c, tps, unclosed, stop, ptps, mtp)
            }
            return nil
        }.first
        let unwrapped = try #require(completion)
        #expect(unwrapped.0 == 64)
        #expect(unwrapped.1 == 128.0)
        #expect(unwrapped.2 == true)
        #expect(unwrapped.3 == "tool_calls")
        // Prefill tok/s measures freshly prefilled tokens only: (512 - 352) / 0.125s = 1280.0
        #expect(unwrapped.4 == 1280.0)
        #expect(unwrapped.5?.verifyCalls == 10)
        #expect(unwrapped.5?.acceptedDraftTokens == 30)
        #expect(unwrapped.5?.bonusTokens == 10)
        #expect(unwrapped.5?.rejectedTokens == 10)
        #expect(unwrapped.5?.avgCommittedPerVerify == 4.0)
    }

    // MARK: - 8. SafeDiskCachePurge TREX Prefix Isolation

    @Test func safeDiskCachePurgeRemovesTrexPrefixSafelyAndRejectsModelBundle() throws {
        let root = try makeTempDir(prefix: "trex-purge")
        defer { try? FileManager.default.removeItem(at: root) }

        let trexDir = root.appendingPathComponent("trex_prefix", isDirectory: true)
        try FileManager.default.createDirectory(at: trexDir, withIntermediateDirectories: true)
        let entryFile = trexDir.appendingPathComponent("entry.bin")
        try Data(repeating: 0xAB, count: 4096).write(to: entryFile)

        // Standalone TREX prefix dir without vMLX cache_index.db purges cleanly
        let result = SafeDiskCachePurge.clear(directory: root)
        #expect(result.error == nil)
        #expect(result.removedFiles == 1)
        #expect(result.reclaimedBytes == 4096)
        #expect(!FileManager.default.fileExists(atPath: trexDir.path))

        // Refuses to clear a directory containing config.json
        try Data("{}".utf8).write(to: root.appendingPathComponent("config.json"))
        let refused = SafeDiskCachePurge.stageClearTrexPrefixCache(in: root).result
        #expect(refused.error != nil)
    }

    // MARK: - 9. Telemetry Field Inversion Fixes (No workingSetBytes / checkpointBytes / unusedBytes)

    @Test func memoryTelemetryNeverUsesWorkingSetCheckpointOrUnusedBytes() {
        let gib: UInt64 = 1_073_741_824
        let mib: UInt64 = 1_048_576
        let modalities = TrexModalities(
            text: .loaded,
            vision: .absent,
            video: .absent,
            audio: .absent,
            engram: .absent
        )
        let mem = TrexMemoryTelemetry(
            processFootprintBytes: 12 * gib,
            processPeakFootprintBytes: 14 * gib,
            processResidentBytes: 11 * gib,
            graphicsFootprintBytes: 6 * gib,
            hostStagingBytes: 64 * mib,
            expertRamBytes: 1 * gib,
            ngramRamBytes: 512 * mib,
            gpuAllocatedBytes: 5 * gib,
            workingSetBytes: 115 * gib,  // MTLDevice.recommendedMaxWorkingSetSize — must NEVER be used!
            holdsResidency: true,
            checkpointBytes: 8 * gib,    // Must NEVER be added to kvCacheRAMBytes!
            unusedBytes: 4 * gib,        // Must NEVER be used as cachePoolBytes!
            loadFootprintBeforeBytes: 2 * gib,
            loadFootprintAfterBytes: 10 * gib,
            loadGpuAllocatedBytes: 6 * gib,
            modalities: modalities
        )
        let ssd = TrexSsdCacheUsage(
            directory: "/tmp/cache/trex_prefix",
            root: "/tmp/cache",
            quotaBytes: 10 * gib,
            sharedQuota: true,
            lowWatermark: 0.9,
            writeBehind: true,
            usedBytes: 1 * gib,
            scopeEntries: 4,
            scopeBytes: 1 * gib,
            stableRootEntries: 1,
            stableRootBytes: 256 * mib,
            untaggedEntries: 0,
            untaggedBytes: 0,
            sessions: [],
            scopes: []
        )
        let usage = TrexCacheUsage(
            model: "test-model",
            policy: "ram+ssd",
            ramEntries: 3,
            ramBytes: 256 * mib,
            ramBudgetBytes: 512 * mib,
            pendingEntries: 0,
            pendingBytes: 0,
            lookups: 10,
            hitsVram: 0,
            hitsRam: 5,
            hitsPending: 0,
            hitsSsd: 2,
            misses: 3,
            bytesWritten: 1 * gib,
            skippedWrites: 0,
            deferredWrites: 0,
            chainedWrites: 0,
            chainSavedBytes: 0,
            writeFailures: 0,
            corruptEntries: 0,
            evictedEntries: 0,
            evictedBytes: 0,
            ramEvictions: 0,
            ssd: ssd,
            usageJson: "{}"
        )

        // Prefers loadGpuAllocatedBytes + expertRamBytes + ngramRamBytes
        let expectedLoadBytes = (6 * gib) + (1 * gib) + (512 * mib)
        #expect(
            TrexTextBackend.computeResidentWeightBytes(
                telemetry: mem,
                fallbackGPUWeightBytes: 999
            ) == expectedLoadBytes
        )

        let combined = TrexTextBackend.combineMemoryTelemetry(
            mem: mem,
            usage: usage,
            fallbackResidentWeightBytes: 999,
            ssdStreamedBytes: 20 * gib
        )
        #expect(combined.residentWeightBytes == expectedLoadBytes)
        #expect(combined.residentWeightBytes != 115 * gib)
        #expect(combined.kvCacheRAMBytes == 256 * mib)
        #expect(combined.cachePoolBytes == 64 * mib)
        #expect(combined.activeGPUBytes == 5 * gib)
        #expect(combined.peakGPUBytes == 14 * gib)
        #expect(combined.kvCacheDiskBytes == 1 * gib)
        #expect(combined.ssdStreamedBytes == 20 * gib)

        // Fallback order when loadGpuAllocatedBytes == 0: live gpuAllocatedBytes -> delta -> inspection
        var liveOnly = mem
        liveOnly.loadGpuAllocatedBytes = 0
        liveOnly.expertRamBytes = 0
        liveOnly.ngramRamBytes = 0
        #expect(
            TrexTextBackend.computeResidentWeightBytes(
                telemetry: liveOnly,
                fallbackGPUWeightBytes: 999
            ) == 5 * gib
        )
        var deltaOnly = liveOnly
        deltaOnly.gpuAllocatedBytes = 0
        #expect(
            TrexTextBackend.computeResidentWeightBytes(
                telemetry: deltaOnly,
                fallbackGPUWeightBytes: 999
            ) == 8 * gib
        )
        var inspectionOnly = deltaOnly
        inspectionOnly.loadFootprintAfterBytes = 1 * gib
        #expect(
            TrexTextBackend.computeResidentWeightBytes(
                telemetry: inspectionOnly,
                fallbackGPUWeightBytes: 999
            ) == 999
        )
    }

    // MARK: - 10. Hot Speculation Toggle vs Reload & Disk Cache Writability

    @Test func speculationReuseKeepsDraftLoadedContainerHotAndReloadsOnDrafterChangeOrMissingHead() {
        let dir = URL(fileURLWithPath: "/tmp/models/spec-model", isDirectory: true)
        let sig = "sig-v1"

        // Draft head loaded: Off <-> On stays hot
        #expect(
            TrexTextBackend.canReuseLoadedEntry(
                loadedSignature: sig,
                loadedDirectory: dir,
                hadDraftHeadLoaded: true,
                loadedSpecDraftPath: "/tmp/dflash2-a",
                loadedSpecDepth: nil,
                nextSignature: sig,
                nextDirectory: dir,
                wantSpeculation: false,
                requestedDraftPath: nil,
                requestedSpecDepth: nil
            ) == true
        )
        #expect(
            TrexTextBackend.canReuseLoadedEntry(
                loadedSignature: sig,
                loadedDirectory: dir,
                hadDraftHeadLoaded: true,
                loadedSpecDraftPath: "/tmp/dflash2-a",
                loadedSpecDepth: nil,
                nextSignature: sig,
                nextDirectory: dir,
                wantSpeculation: true,
                requestedDraftPath: "/tmp/dflash2-a",
                requestedSpecDepth: nil
            ) == true
        )
        // Changing drafter path while On requires reload
        #expect(
            TrexTextBackend.canReuseLoadedEntry(
                loadedSignature: sig,
                loadedDirectory: dir,
                hadDraftHeadLoaded: true,
                loadedSpecDraftPath: "/tmp/dflash2-a",
                loadedSpecDepth: nil,
                nextSignature: sig,
                nextDirectory: dir,
                wantSpeculation: true,
                requestedDraftPath: "/tmp/dflash2-b",
                requestedSpecDepth: nil
            ) == false
        )
        // Enabling speculation when no draft head was loaded requires reload
        #expect(
            TrexTextBackend.canReuseLoadedEntry(
                loadedSignature: sig,
                loadedDirectory: dir,
                hadDraftHeadLoaded: false,
                loadedSpecDraftPath: nil,
                loadedSpecDepth: nil,
                nextSignature: sig,
                nextDirectory: dir,
                wantSpeculation: true,
                requestedDraftPath: nil,
                requestedSpecDepth: nil
            ) == false
        )
    }

    @Test func unwritableDiskCacheDirectoryDowngradesCleanlyToRamOnly() {
        let modelDir = URL(fileURLWithPath: "/tmp/models/test-model", isDirectory: true)
        let devNullSentinel = URL(fileURLWithPath: "/dev/null/osaurus-evals-memory-only-kv", isDirectory: true)
        #expect(TrexTextBackend.isDiskCacheDirectoryUsable(devNullSentinel) == false)

        var runtime = VMLXServerRuntimeSettings()
        runtime.cache.prefix.enabled = true
        runtime.cache.pagedKV.enabled = false
        runtime.cache.blockDisk.enabled = true

        let cfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/test-model",
            modelName: "test-model",
            directory: modelDir,
            runtimeSettings: runtime,
            backendSettings: LocalRuntimeBackendSettings(defaultChoice: .trex),
            effectiveDiskCacheDir: devNullSentinel
        )
        #expect(cfg.prefixCache?.policy == .ram)
        #expect(cfg.prefixCache?.directory == nil)
        #expect(cfg.prefixCache?.writeBehind == false)
        #expect(cfg.prefixCache?.ssdMiB == nil)
        #expect(cfg.prefixCache?.ssdMaxPct == nil)
        #expect((cfg.prefixCache?.ramMiB ?? 0) > 0)
    }

    // MARK: - 11. Probe toolChoiceJson, Stripped Template Kwargs, Empty Stops & Topology Mapping

    @Test func probeTemplateExtractionForwardsToolChoiceAndStripsHoistedThinking() throws {
        let autoFields = try TrexTextBackend.extractProbeTemplateFields(
            from: [
                "tool_choice": .string("auto"),
                "enable_thinking": .bool(true),
                "reasoning_effort": .string("high"),
                "preserve_thinking": .bool(true),
            ],
            explicitThinking: nil,
            explicitReasoningEffort: nil
        )
        #expect(autoFields.toolChoiceJSON == "\"auto\"")
        #expect(autoFields.thinking == true)
        #expect(autoFields.reasoningEffort == "high")
        #expect(autoFields.templateKwargsJSON?.contains("preserve_thinking") == true)
        #expect(autoFields.templateKwargsJSON?.contains("tool_choice") != true)
        #expect(autoFields.templateKwargsJSON?.contains("enable_thinking") != true)
        #expect(autoFields.templateKwargsJSON?.contains("reasoning_effort") != true)

        let fnFields = try TrexTextBackend.extractProbeTemplateFields(
            from: [
                "tool_choice": .string("required"),
                "tool_choice_name": .string("read_file"),
            ],
            explicitThinking: false,
            explicitReasoningEffort: "low"
        )
        #expect(fnFields.toolChoiceJSON?.contains("read_file") == true)
        #expect(fnFields.thinking == false)
        #expect(fnFields.reasoningEffort == "low")
        #expect(fnFields.templateKwargsJSON == nil)

        // Empty stop strings are stripped and hoisted thinking/effort never double-apply in UserInput
        let req = LocalGenerationRequest(
            modelId: "org/m",
            modelName: "m",
            directory: URL(fileURLWithPath: "/tmp/m"),
            messages: [LocalChatMessage(role: .user, content: "hi")],
            templateContext: [
                "enable_thinking": .bool(true),
                "reasoning_effort": .string("medium"),
                "preserve_thinking": .bool(true),
            ],
            stopSequences: ["", "END", ""]
        )
        let params = TrexTextBackend.makeGenerateParameters(from: req)
        #expect(params.extraStopStrings == ["END"])
        #expect(params.thinking == true)
        #expect(params.reasoningEffort == "medium")

        let topo = TrexCacheTopology(
            layerCount: 40,
            kvLayerCount: 16,
            slidingWindowLayerCount: 8,
            recurrentLayerCount: 24,
            effectiveKvQuant: "tq4"
        )
        let mappedTopo = TrexTextBackend.mapCacheTopology(topo)
        #expect(mappedTopo.layerCount == 40)
        #expect(mappedTopo.turboQuantKVLayerCount == 8)
        #expect(mappedTopo.rotatingKVLayerCount == 8)
        #expect(mappedTopo.mambaLayerCount == 24)
        #expect(mappedTopo.requiresSSMCompanionState == true)
    }

    @Test func acceleratorModeMapsAneCoremlCleanly() {
        #expect(TrexTextBackend.resolvedAcceleratorMode(.auto) == "auto")
        #expect(TrexTextBackend.resolvedAcceleratorMode(.metal) == "metal")
        #expect(TrexTextBackend.resolvedAcceleratorMode(.aneCoreml) == "ane-coreml")
    }
    #endif

    // MARK: - 12. Engine-Neutral Contract Tests (Bootstrap, Accelerator Decoding, Sampling, Memory Safety, Purge, GGUF Discovery)

    @Test func localRuntimeBootstrapRegistersAllCompiledBackends() async {
        await TrexBackendRegistryTestLock.shared.withLock {
            LocalRuntimeBootstrap.registerBackends()
            #if canImport(TrexLM)
                #expect(LocalRuntimeBackends.trexText != nil)
                #expect(LocalRuntimeBackends.trexBundleInspector != nil)
                #expect(LocalRuntimeBackends.trexEmbedding != nil)
                #expect(LocalRuntimeBackends.trexDecision != nil)
                #expect(LocalRuntimeBackends.trexPrivacyNER != nil)
                #expect(LocalRuntimeBackends.trexImageVideo != nil)
            #else
                #expect(LocalRuntimeBackends.trexText == nil)
                #expect(LocalRuntimeBackends.trexBundleInspector == nil)
            #endif
        }
    }

    @Test func acceleratorModeDecodesAneCoremlAndLegacyPersistedValues() throws {
        #expect(TrexAcceleratorMode.aneCoreml.rawValue == "ane-coreml")
        #expect(TrexAcceleratorMode.aneCoreml.displayName == "ANE / CoreML")

        let decode: (String) throws -> TrexAcceleratorMode = { raw in
            try JSONDecoder().decode(TrexAcceleratorMode.self, from: Data("\"\(raw)\"".utf8))
        }
        #expect(try decode("auto") == .auto)
        #expect(try decode("metal") == .metal)
        #expect(try decode("ane-coreml") == .aneCoreml)
        #expect(try decode("nax") == .metal)
        #expect(try decode("cpu") == .auto)
    }

    @Test func samplingMergeTemplateHoistingAndMemorySafetyExclusionOfSSDBytes() throws {
        // Sampling: per-request overrides runtime defaults; nil when both unset preserves bundle defaults
        var defaults = VMLXServerGenerationDefaults()
        defaults.temperature = 0.7
        defaults.topP = 0.9
        defaults.topK = 50
        defaults.minP = 0.04
        defaults.repetitionPenalty = 1.1
        defaults.maxTokens = 1024

        let implicitParams = GenerationParameters(
            temperature: 0.2,
            maxTokens: 256,
            maxTokensExplicit: false,
            samplingParametersAreImplicit: true,
            modelOptions: ["preserveThinking": .bool(true)],
            templateKwargs: [
                "enable_thinking": .bool(true),
                "reasoning_effort": .string("high"),
            ]
        )
        let merged = ModelRuntime.resolveTrexSampling(parameters: implicitParams, runtimeDefaults: defaults)
        #expect(merged.temperature == Float(0.7))
        #expect(merged.topP == Float(0.9))
        #expect(merged.topK == 50)
        #expect(merged.minP == Float(0.04))
        #expect(merged.repetitionPenalty == Float(1.1))
        #expect(merged.maxTokens == 1024)

        let emptyDefaults = VMLXServerGenerationDefaults()
        let unsetMerged = ModelRuntime.resolveTrexSampling(parameters: implicitParams, runtimeDefaults: emptyDefaults)
        #expect(unsetMerged.temperature == nil)
        #expect(unsetMerged.topP == nil)
        #expect(unsetMerged.topK == nil)
        #expect(unsetMerged.minP == nil)
        #expect(unsetMerged.repetitionPenalty == nil)
        #expect(unsetMerged.maxTokens == nil)

        // Template context: preserveThinking forwarded, enable_thinking & reasoning_effort stripped
        let tpl = ModelRuntime.resolveTrexTemplateAndThinking(parameters: implicitParams, toolChoice: .auto)
        #expect(tpl.thinking == true)
        #expect(tpl.reasoningEffort == "high")
        #expect(tpl.templateContext["preserve_thinking"] == .bool(true))
        #expect(tpl.templateContext["enable_thinking"] == nil)
        #expect(tpl.templateContext["reasoning_effort"] == nil)
        #expect(tpl.templateContext["tool_choice"] == .string("auto"))

        // Memory Safety admission excludes ssdResidentBytes
        let gib: UInt64 = 1_073_741_824
        var strictSettings = VMLXServerRuntimeSettings()
        strictSettings.memorySafety.mode = .strict
        strictSettings.memorySafety.customPhysicalMemoryFraction = 0.50
        let fakeDir = URL(fileURLWithPath: "/tmp/fake-trex-bundle", isDirectory: true)
        let hostRAM = ProcessInfo.processInfo.physicalMemory

        // 2 GB GPU + 2× hostRAM SSD-resident must be ALLOWED because ssdResidentBytes is excluded
        let ssdStreamedInspection = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3",
            format: .jangtq,
            supportedEngines: [.trex],
            totalWeightBytes: 2 * gib + hostRAM * 2,
            gpuResidentWeightBytes: 2 * gib,
            ssdResidentBytes: hostRAM * 2
        )
        let allowed = ModelRuntime.evaluateTrexMemorySafetyAdmission(
            modelName: "ssd-streamed",
            directory: fakeDir,
            runtimeSettings: strictSettings,
            inspectionOverride: ssdStreamedInspection,
            physicalMemoryBytes: hostRAM
        )
        #expect(allowed.refusal == nil)
        #expect(allowed.decision.allowed == true)

        // 2× hostRAM GPU resident must be REFUSED on 50% budget
        let oversizedInspection = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3",
            format: .mlx,
            supportedEngines: [.trex],
            totalWeightBytes: hostRAM * 2,
            gpuResidentWeightBytes: hostRAM * 2,
            ssdResidentBytes: 0
        )
        let refused = ModelRuntime.evaluateTrexMemorySafetyAdmission(
            modelName: "too-big",
            directory: fakeDir,
            runtimeSettings: strictSettings,
            inspectionOverride: oversizedInspection,
            physicalMemoryBytes: hostRAM
        )
        #expect(refused.refusal != nil)
        #expect(refused.decision.allowed == false)
    }

    @Test func safeDiskCachePurgeTreatsEmptyDirectoryAsZeroBytesAndResolvesGGUFFiles() throws {
        let root = try makeTempDir(prefix: "empty-cache-purge")
        defer { try? FileManager.default.removeItem(at: root) }

        // First clear on empty directory (and 2nd click after clearing trex_prefix) succeeds with 0 bytes
        let emptyResult = SafeDiskCachePurge.clear(directory: root)
        #expect(emptyResult.error == nil)
        #expect(emptyResult.reclaimedBytes == 0)
        #expect(emptyResult.removedFiles == 0)

        // trexPrefixCacheBytes measures regular files inside trex_prefix
        let trexDir = root.appendingPathComponent("trex_prefix", isDirectory: true)
        try FileManager.default.createDirectory(at: trexDir, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 2048).write(to: trexDir.appendingPathComponent("slot.bin"))
        #expect(SafeDiskCachePurge.trexPrefixCacheBytes(in: root) == 2048)

        let firstClear = SafeDiskCachePurge.clear(directory: root)
        #expect(firstClear.error == nil)
        #expect(firstClear.reclaimedBytes == 2048)
        let secondClear = SafeDiskCachePurge.clear(directory: root)
        #expect(secondClear.error == nil)
        #expect(secondClear.reclaimedBytes == 0)

        // Standalone .gguf file discovery via resolveLocalModelDirectory
        let modelsRoot = try makeTempDir(prefix: "gguf-discovery")
        defer { try? FileManager.default.removeItem(at: modelsRoot) }
        let orgDir = modelsRoot.appendingPathComponent("bartowski", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        let ggufURL = orgDir.appendingPathComponent("Llama-3.2-1B-Q4.gguf")
        try writeMinimalGGUF(at: ggufURL, architecture: "llama")

        #expect(
            ModelRuntime.resolveLocalModelDirectory(forModelId: "bartowski/Llama-3.2-1B-Q4.gguf", in: modelsRoot)?
                .resolvingSymlinksInPath() == ggufURL.resolvingSymlinksInPath()
        )
        #expect(
            ModelRuntime.resolveLocalModelDirectory(forModelId: "bartowski/Llama-3.2-1B-Q4", in: modelsRoot)?
                .resolvingSymlinksInPath() == ggufURL.resolvingSymlinksInPath()
        )
        #expect(
            ModelRuntime.resolveLocalModelDirectory(forModelId: "Llama-3.2-1B-Q4", in: modelsRoot)?
                .resolvingSymlinksInPath() == ggufURL.resolvingSymlinksInPath()
        )

        // BatchDiagnosticsSnapshot merge combines vMLX + TREX counters without double-counting loadedModelCount
        let vmlxSnap = BatchDiagnosticsSnapshot(
            pendingCount: 1,
            activeCount: 1,
            activeHighWatermark: 2,
            configuredEngineCapacity: 2,
            nominalAvailableCapacity: 1,
            engineCapacitySummary: "vmlx-m: 2",
            decodeSplitCount: 0,
            turboQuantCompressions: 0,
            isAcceptingRequests: true,
            loadedModelCount: 2,
            prefixHits: 3,
            diskL2Hits: 1,
            diskL2Stores: 2
        )
        let trexSnap = BatchDiagnosticsSnapshot(
            pendingCount: 0,
            activeCount: 2,
            activeHighWatermark: 3,
            configuredEngineCapacity: 4,
            nominalAvailableCapacity: 2,
            engineCapacitySummary: "trex-m: 4",
            decodeSplitCount: 0,
            turboQuantCompressions: 0,
            isAcceptingRequests: true,
            loadedModelCount: 1,
            hybridModelCount: 1,
            prefixHits: 7,
            diskL2Hits: 4,
            diskL2Stores: 5
        )
        let merged = try #require(ModelRuntime.mergeBatchDiagnosticsSnapshots(vmlxSnap, trexSnap))
        #expect(merged.activeCount == 3)
        #expect(merged.activeHighWatermark == 3)
        #expect(merged.loadedModelCount == 2)
        #expect(merged.hybridModelCount == 1)
        #expect(merged.prefixHits == 10)
        #expect(merged.diskL2Hits == 5)
        #expect(merged.diskL2Stores == 7)
    }

    @Test("Prefill tier normalization, speculation receipt parsing, and full-vocab probe classes")
    func prefillTierSpeculationSummaryAndProbeClassContract() {
        #if canImport(TrexLM)
        // SSD progress detail normalizes to Osaurus's "disk" label while RAM stays "ram".
        #expect(TrexTextBackend.normalizePrefillDetail("ssd") == "disk")
        #expect(TrexTextBackend.normalizePrefillDetail("SSD") == "disk")
        #expect(TrexTextBackend.normalizePrefillDetail("ram") == "ram")
        #expect(TrexTextBackend.normalizePrefillDetail(nil) == nil)

        // extractSpeculationSummary reads TREX load receipt's `effective` / `proposer` keys
        // so AR-only models ("effective": "off") never show a false Spec badge in UI.
        let arReceipt = #"{"speculation":{"requested":"auto","effective":"off","depth":null}}"#
        #expect(TrexTextBackend.extractSpeculationSummary(fromReceiptJSON: arReceipt) == "off")

        let dflashReceipt = #"{"speculation":{"requested":"auto","effective":"dflash2","depth":4}}"#
        #expect(TrexTextBackend.extractSpeculationSummary(fromReceiptJSON: dflashReceipt) == "dflash2")
        #endif

        // LocalNextTokenProbeRequest / Result carry full-vocab classes and reasoning/restore metadata.
        let req = LocalNextTokenProbeRequest(
            modelName: "qwen3-0.6b-4bit",
            messages: [LocalChatMessage(role: .user, content: "hi")],
            topK: 5,
            classes: [.toolCallStart, .reasoningStart, .endOfTurn, .tokens([42])]
        )
        #expect(req.classes.count == 4)
        let res = LocalNextTokenProbeResult(
            promptTokenCount: 12,
            topTokens: [LocalTokenLogProb(tokenId: 1, token: "hi", logProb: -0.5)],
            classLogprobs: [
                LocalTokenClassMass(tokenClass: .toolCallStart, logProb: -2.0, prob: 0.135, tokenIds: [151657])
            ],
            reasoningOpen: false,
            restoredTokenCount: 10
        )
        #expect(res.classLogprobs.first?.tokenIds == [151657])
        #expect(res.restoredTokenCount == 10)
    }

    // MARK: - 13. Wave 2A Contract Tests (KV Window, SSD Cap Parity, Signature Stability, prefer_q8, useMmap, Prefill Chunk, MoE/GGUF Sizing, Ownership & Residency)

    #if canImport(TrexLM)
    @Test("Wave 2A: maxKVSizeMinPrompt, automaticMemoryLimitsDisabled, automatic SSD MiB, stable load signature, prefer_q8, ngram auto nil, prefillChunk & drafter compatibility")
    func wave2ALoadConfigurationAndSignatureContracts() throws {
        let modelDir = URL(fileURLWithPath: "/tmp/models/wave2a-model", isDirectory: true)
        let diskRoot = URL(fileURLWithPath: "/tmp/osaurus-cache-wave2a", isDirectory: true)

        // 1. Default Safe Auto: 65536 * 2.0 = 131072, automatic SSD uses diskCacheCap -> ssdMiB > 0 & ssdMaxPct == nil,
        //    ngramTables == nil on .auto, useMmap matches plan.loadConfiguration.useMmapSafetensors.
        var runtime = VMLXServerRuntimeSettings()
        runtime.memorySafety.mode = .safeAuto
        runtime.cache.prefix.enabled = true
        runtime.cache.blockDisk.enabled = true
        runtime.cache.blockDisk.maxSizePercent = nil
        runtime.cache.blockDisk.maxSizeGB = nil
        runtime.cache.defaultMaxKVSize = nil
        runtime.cache.longPromptMultiplier = 2.0
        runtime.cache.liveKVCodec = .int8
        runtime.concurrency.prefillStepSize = nil

        // Seed vMLX ModelPrefillTuningStore for this model name; TREX MUST ignore it!
        let tuningDir = try makeTempDir(prefix: "trex-prefill-tuning")
        defer { try? FileManager.default.removeItem(at: tuningDir) }
        let tuningURL = tuningDir.appendingPathComponent("prefill-tuning.json")

        let backendAuto = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexMemory: .auto,
            trexSpeculation: .auto,
            trexNgramPlacement: .auto,
            trexAccelerator: .auto
        )
        let expectedPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: runtime,
            baseLoadConfiguration: .osaurusProduction,
            bundleFacts: nil,
            host: MemoryStatus.snapshot()
        )
        let expectedCap = ModelRuntime.diskCacheCap(for: runtime.cache, directory: diskRoot)
        let expectedMiB = max(1, UInt64(expectedCap.capBytes) / 1_048_576)

        let cfg = try ModelPrefillTuningStore.$fileURLOverrideForTests.withValue(tuningURL) {
            try ModelPrefillTuningStore.save(
                record: .init(
                    prefillStepSize: 256,
                    chip: nil,
                    measuredAt: "2026-12-21",
                    benchTTFTMs: 100
                ),
                for: "wave2a-tuned-model"
            )
            #expect(ModelPrefillTuningStore.tunedStepSize(for: "wave2a-tuned-model") == 256)
            return TrexTextBackend.makeLoadConfiguration(
                modelId: "org/wave2a-tuned-model",
                modelName: "wave2a-tuned-model",
                directory: modelDir,
                runtimeSettings: runtime,
                backendSettings: backendAuto,
                effectiveDiskCacheDir: diskRoot
            )
        }
        #expect(cfg.maxKVSize == 65_536)
        #expect(cfg.maxKVSizeMinPrompt == 131_072)
        #expect(cfg.kvQuant == "prefer_q8")
        #expect(cfg.useMmap == expectedPlan.loadConfiguration.useMmapSafetensors)
        #expect(cfg.ngramTables == nil)
        #expect(cfg.prefillChunk == nil)
        #expect(cfg.prefixCache?.ssdMaxPct == nil)
        let actualSsdMiB = try #require(cfg.prefixCache?.ssdMiB)
        #expect(abs(Int64(actualSsdMiB) - Int64(expectedMiB)) <= 64)
        #expect(cfg.contextLengthCap == nil)

        // 2. automaticMemoryLimitsDisabled clears maxKVSize & maxKVSizeMinPrompt unless explicitly set by user.
        var noAutoLimits = runtime
        noAutoLimits.memorySafety.mode = .diagnosticDangerous
        noAutoLimits.memorySafety.customPhysicalMemoryFraction = nil
        noAutoLimits.cache.defaultMaxKVSize = nil
        let uncappedCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/wave2a-tuned-model",
            modelName: "wave2a-tuned-model",
            directory: modelDir,
            runtimeSettings: noAutoLimits,
            backendSettings: backendAuto,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(uncappedCfg.maxKVSize == nil)
        #expect(uncappedCfg.maxKVSizeMinPrompt == nil)

        var explicitUnderDangerous = noAutoLimits
        explicitUnderDangerous.cache.defaultMaxKVSize = 32_768
        explicitUnderDangerous.cache.longPromptMultiplier = 1.5
        let explicitCfg = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/wave2a-tuned-model",
            modelName: "wave2a-tuned-model",
            directory: modelDir,
            runtimeSettings: explicitUnderDangerous,
            backendSettings: backendAuto,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(explicitCfg.maxKVSize == 32_768)
        #expect(explicitCfg.maxKVSizeMinPrompt == 49_152)

        // 3. Dynamic SSD budget jitter MUST NOT change computeLoadSignature,
        //    whereas explicit RAM budget changes DO invalidate the load signature.
        var cfgAltQuota = cfg
        cfgAltQuota.prefixCache?.ssdMiB = (cfg.prefixCache?.ssdMiB ?? 1024) + 512
        let sig1 = TrexTextBackend.computeLoadSignature(
            directory: modelDir,
            backendWeightSignature: backendAuto.trexWeightLoadSignature,
            prefixCacheSignature: LocalPrefixCachePlan.ssd(directory: diskRoot, budgetBytes: 10_000_000_000).signature,
            loadConfiguration: cfg
        )
        let sig2 = TrexTextBackend.computeLoadSignature(
            directory: modelDir,
            backendWeightSignature: backendAuto.trexWeightLoadSignature,
            prefixCacheSignature: LocalPrefixCachePlan.ssd(directory: diskRoot, budgetBytes: 9_800_000_000).signature,
            loadConfiguration: cfgAltQuota
        )
        #expect(sig1 == sig2)

        var cfgAltRam = cfg
        cfgAltRam.prefixCache?.ramMiB = (cfg.prefixCache?.ramMiB ?? 0) + 256
        let sigRam = TrexTextBackend.computeLoadSignature(
            directory: modelDir,
            backendWeightSignature: backendAuto.trexWeightLoadSignature,
            prefixCacheSignature: LocalPrefixCachePlan.ssd(directory: diskRoot, budgetBytes: 10_000_000_000).signature,
            loadConfiguration: cfgAltRam
        )
        #expect(sig1 != sigRam)

        // 4. Global dflash2DrafterPath compatibility guard in .auto mode.
        let targetDir = try makeTempDir(prefix: "trex-target-dims")
        defer { try? FileManager.default.removeItem(at: targetDir) }
        try Data(#"{"model_type":"qwen3","hidden_size":4096,"vocab_size":151936}"#.utf8)
            .write(to: targetDir.appendingPathComponent("config.json"))

        let matchingDraftDir = try makeTempDir(prefix: "trex-draft-match")
        defer { try? FileManager.default.removeItem(at: matchingDraftDir) }
        try Data(#"{"model_type":"dflash","hidden_size":4096,"vocab_size":151936}"#.utf8)
            .write(to: matchingDraftDir.appendingPathComponent("config.json"))

        let mismatchDraftDir = try makeTempDir(prefix: "trex-draft-mismatch")
        defer { try? FileManager.default.removeItem(at: mismatchDraftDir) }
        try Data(#"{"model_type":"dflash","hidden_size":2048,"vocab_size":151936}"#.utf8)
            .write(to: mismatchDraftDir.appendingPathComponent("config.json"))

        #expect(
            TrexTextBackend.resolveCompatibleSpecDraftPath(
                globalDraftPath: matchingDraftDir.path,
                explicitOverride: nil,
                targetDirectory: targetDir,
                mtpMode: .auto,
                speculationOff: false
            ) == matchingDraftDir.path
        )
        #expect(
            TrexTextBackend.resolveCompatibleSpecDraftPath(
                globalDraftPath: mismatchDraftDir.path,
                explicitOverride: nil,
                targetDirectory: targetDir,
                mtpMode: .auto,
                speculationOff: false
            ) == nil
        )
        // If target has its own bundled drafter subdir, ignore global dflash2DrafterPath in .auto mode.
        let bundledDspark = targetDir.appendingPathComponent("dspark", isDirectory: true)
        try FileManager.default.createDirectory(at: bundledDspark, withIntermediateDirectories: true)
        #expect(
            TrexTextBackend.resolveCompatibleSpecDraftPath(
                globalDraftPath: matchingDraftDir.path,
                explicitOverride: nil,
                targetDirectory: targetDir,
                mtpMode: .auto,
                speculationOff: false
            ) == nil
        )

        // 5. Receipt parsing extracts proposer and start_hint.
        let parsedReceipt = TrexTextBackend.extractSpeculationReceiptInfo(
            fromReceiptJSON: #"{"speculation":{"proposer":"dspark","start_hint":5}}"#
        )
        #expect(parsedReceipt.proposer == "dspark")
        #expect(parsedReceipt.startHint == 5)

        // 6. wiredResidencyBytes flows through combineMemoryTelemetry.
        let modalities = TrexModalities(
            text: .loaded, vision: .absent, video: .absent, audio: .absent, engram: .absent
        )
        let wiredMem = TrexMemoryTelemetry(
            processFootprintBytes: 8_000_000_000,
            processPeakFootprintBytes: 9_000_000_000,
            processResidentBytes: 7_500_000_000,
            graphicsFootprintBytes: 4_000_000_000,
            hostStagingBytes: 32_000_000,
            expertRamBytes: 0,
            ngramRamBytes: 0,
            gpuAllocatedBytes: 4_000_000_000,
            workingSetBytes: 64_000_000_000,
            holdsResidency: true,
            wiredResidencyBytes: 3_500_000_000,
            checkpointBytes: 0,
            unusedBytes: 0,
            loadFootprintBeforeBytes: 1_000_000_000,
            loadFootprintAfterBytes: 5_000_000_000,
            loadGpuAllocatedBytes: 4_000_000_000,
            modalities: modalities
        )
        let wiredCombined = TrexTextBackend.combineMemoryTelemetry(
            mem: wiredMem,
            usage: nil,
            fallbackResidentWeightBytes: 0,
            ssdStreamedBytes: 0
        )
        #expect(wiredCombined.wiredResidencyBytes == 3_500_000_000)
    }
    #endif

    @Test("Wave 2A: SSD-MoE routedExpertBytes, ngram-in-RAM sizing, 16GB calibration & GGUF weight sizing")
    func wave2AEngineAwareWeightSizingAndGGUFContracts() throws {
        let gib: UInt64 = 1_073_741_824
        let fakeDir = URL(fileURLWithPath: "/tmp/wave2a-fake-moe", isDirectory: true)

        // 100 GB MoE bundle: 8 GB shared/attention + 92 GB routed experts + 10 GB PLE/n-gram on SSD
        let moeInspection = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3_moe",
            format: .jang,
            supportedEngines: [.trex],
            totalWeightBytes: 110 * gib,
            gpuResidentWeightBytes: 100 * gib,
            ssdResidentBytes: 10 * gib,
            routedExpertBytes: 92 * gib,
            isMoE: true,
            supportsExpertOffload: true
        )

        // Under trexMemory == .ssd: routedExpertBytes subtracted (+ bounded 512 MiB expert cache allowance).
        let ssdSettings = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexMemory: .ssd,
            trexNgramPlacement: .auto
        )
        let ssdBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe-100b",
            modelName: "moe-100b",
            directory: fakeDir,
            engine: .trex,
            backendSettings: ssdSettings,
            inspectionOverride: moeInspection
        )
        #expect(ssdBytes == 8 * gib + ModelRuntime.trexSSDExpertCacheAllowanceBytes)

        // Under trexNgramPlacement == .ram: ssdResidentBytes (10 GiB) is added to resident GPU bytes!
        let ngramRamSettings = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexMemory: .ram,
            trexNgramPlacement: .ram
        )
        let ngramRamBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe-100b",
            modelName: "moe-100b",
            directory: fakeDir,
            engine: .trex,
            backendSettings: ngramRamSettings,
            inspectionOverride: moeInspection
        )
        #expect(ngramRamBytes == 110 * gib)

        // 16 GB Mac calibration: 9.5–10 GB dense model AND 100 GB SSD-streamed MoE
        // MUST fit within a 16 GB Mac's 70% Safe Auto budget (11.2 GiB)!
        let budget16GBSafeAuto = UInt64(Double(16 * gib) * 0.70)  // 11.2 GiB
        let ws10GB = try #require(
            ModelRuntime.estimatedTrexWorkingSetBytes(
                residentWeightBytes: 10 * gib,
                physicalMemoryBytes: 16 * gib
            )
        )
        #expect(ws10GB <= budget16GBSafeAuto)
        let ws100GBMoE = try #require(
            ModelRuntime.estimatedTrexWorkingSetBytes(
                residentWeightBytes: ssdBytes,
                physicalMemoryBytes: 16 * gib
            )
        )
        #expect(ws100GBMoE <= budget16GBSafeAuto)

        // End-to-end strict MemorySafety admission at the exact 11.2 GiB ceiling
        let hostRAM = ProcessInfo.processInfo.physicalMemory
        var strict11_2GiB = VMLXServerRuntimeSettings()
        strict11_2GiB.memorySafety.mode = .strict
        strict11_2GiB.memorySafety.customPhysicalMemoryFraction =
            min(0.95, Double(budget16GBSafeAuto) / Double(max(1, hostRAM)))

        let dense10GB = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3",
            format: .gguf,
            supportedEngines: [.trex],
            totalWeightBytes: 10 * gib,
            gpuResidentWeightBytes: 10 * gib,
            ssdResidentBytes: 0,
            routedExpertBytes: 0
        )
        let eval10GB = ModelRuntime.evaluateTrexMemorySafetyAdmission(
            modelName: "dense-10gb",
            directory: fakeDir,
            runtimeSettings: strict11_2GiB,
            backendSettings: LocalRuntimeBackendSettings(defaultChoice: .trex, trexMemory: .auto),
            inspectionOverride: dense10GB,
            physicalMemoryBytes: 16 * gib
        )
        #expect(eval10GB.refusal == nil)
        #expect(eval10GB.decision.allowed == true)

        let eval100GBMoE = ModelRuntime.evaluateTrexMemorySafetyAdmission(
            modelName: "moe-100b",
            directory: fakeDir,
            runtimeSettings: strict11_2GiB,
            backendSettings: ssdSettings,
            inspectionOverride: moeInspection,
            physicalMemoryBytes: 16 * gib
        )
        #expect(eval100GBMoE.refusal == nil)
        #expect(eval100GBMoE.decision.allowed == true)

        // GGUF weight sizing: both standalone .gguf file and directory with *.gguf shards report > 0!
        let ggufDir = try makeTempDir(prefix: "trex-gguf-size")
        defer { try? FileManager.default.removeItem(at: ggufDir) }
        let shard1 = ggufDir.appendingPathComponent("model-00001-of-00002.gguf")
        let shard2 = ggufDir.appendingPathComponent("model-00002-of-00002.gguf")
        try writeMinimalGGUF(at: shard1, architecture: "llama")
        try writeMinimalGGUF(at: shard2, architecture: "llama")
        let expectedFileSize = (try FileManager.default.attributesOfItem(atPath: shard1.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(expectedFileSize > 0)
        #expect(ModelRuntime.measureWeightsSizeBytesForTests(at: shard1) == expectedFileSize)
        #expect(ModelRuntime.measureWeightsSizeBytesForTests(at: ggufDir) == expectedFileSize * 2)
    }

    @Test("Wave 2A: preloadOnTrex preserves parent ownership (never stamps restoreOwnershipToken), tracks keepCacheInRAMOverride, and isResident matches aliases")
    func wave2APreloadOnTrexOwnershipAndIsResidentAliasContracts() async throws {
        guard LocalRuntimeBackends.isTrexLinked else { return }
        await TrexBackendRegistryTestLock.shared.withLock {
            let priorBackend = LocalRuntimeBackends.trexText
            let priorSettings = LocalRuntimeBackendStore.shared.settings()
            let priorScanOverride = ModelManager.scanLocalModelsOverrideForTests
            let root = try? makeTempDir(prefix: "trex-preload-residency")
            guard let root else {
                Issue.record("Failed to create temp directory")
                return
            }
            defer {
                LocalRuntimeBackends.registerTrexText(priorBackend)
                LocalRuntimeBackendStore.shared.save(priorSettings)
                ModelManager.scanLocalModelsOverrideForTests = priorScanOverride
                ModelManager.invalidateLocalModelsCache()
                try? FileManager.default.removeItem(at: root)
            }

            let orgDir = root.appendingPathComponent("test-org", isDirectory: true)
            let bundleDir = orgDir.appendingPathComponent("Wave2A-Parent-Model", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
                try Data(#"{"model_type":"qwen3"}"#.utf8)
                    .write(to: bundleDir.appendingPathComponent("config.json"))
                try writeMinimalTokenizerJSON(at: bundleDir.appendingPathComponent("tokenizer.json"))
                try writeMinimalSafetensors(at: bundleDir.appendingPathComponent("model.safetensors"))
            } catch {
                Issue.record("Failed to write synthetic model bundle: \(error)")
                return
            }

            let mockBackend = StubTrexResidencyBackend()
            LocalRuntimeBackends.registerTrexText(mockBackend)
            ModelManager.scanLocalModelsOverrideForTests = { _ in
                ModelManager.scanLocalModels(at: root)
            }
            ModelManager.invalidateLocalModelsCache()
            _ = await ModelManager.discoverLocalModelsOffMain()

            guard let installed = ModelManager.findInstalledModel(named: "test-org/Wave2A-Parent-Model") else {
                Issue.record("Synthetic model not discovered by ModelManager")
                return
            }

            LocalRuntimeBackendStore.shared.update { settings in
                settings.modelOverrides[installed.id] = .trex
                settings.modelOverrides[installed.name] = .trex
            }

            let innerChildToken = ModelResidencyOwnershipToken()
            let outerParentToken = ModelResidencyOwnershipToken()

            // Restore parent with `restoreOwnershipToken: innerChildToken` inside
            // `withParentOwnership` (outerParentToken): the restored parent MUST NOT
            // inherit `innerChildToken` as its `childOwnershipToken`!
            let lease = ChatResidencyLease(
                unloadedModelNames: [installed.name],
                parentKeepCacheInRAM: true,
                parentOwnershipToken: outerParentToken,
                childOwnershipToken: innerChildToken
            )
            do {
                try await lease.withParentOwnership {
                    try await ModelRuntime.shared.preload(
                        name: installed.name,
                        intent: .handoffRestore,
                        restoreOwnershipToken: lease.childOwnershipToken,
                        restoreSource: .chatUI,
                        keepCacheInRAM: lease.parentKeepCacheInRAM
                    )
                }
            } catch {
                Issue.record("preloadOnTrex failed: \(error)")
                return
            }

            defer {
                Task {
                    _ = await ModelRuntime.shared.unload(name: installed.name)
                }
            }

            // P0-1: innerChildToken must NOT own the restored parent; outerParentToken MUST!
            let ownedByInnerChild = await ModelRuntime.shared.childOwnedResidentNames(by: innerChildToken)
            let ownedByOuterParent = await ModelRuntime.shared.childOwnedResidentNames(by: outerParentToken)
            #expect(!ownedByInnerChild.contains(installed.name))
            #expect(ownedByOuterParent.contains(installed.name))

            // P0-4: keepCacheInRAMOverride tracked for TREX!
            #expect(await ModelRuntime.shared.keepCacheInRAMOverride(named: installed.name) == true)
            #expect(await mockBackend.lastLoadRequest?.keepCacheInRAMOverride == true)

            // P1: ModelRuntime.isResident(name:) matches repo ID, canonical name, and case-insensitive aliases!
            #expect(await ModelRuntime.shared.isResident(name: installed.name) == true)
            #expect(await ModelRuntime.shared.isResident(name: installed.id) == true)
            #expect(await ModelRuntime.shared.isResident(name: installed.name.uppercased()) == true)
            #expect(await ModelRuntime.shared.isResident(name: "nonexistent-model-xyz") == false)

            // Unload cleans up cleanly.
            _ = await ModelRuntime.shared.unload(name: installed.name)
            #expect(await ModelRuntime.shared.isResident(name: installed.name) == false)
            #expect(await ModelRuntime.shared.keepCacheInRAMOverride(named: installed.name) == nil)
        }
    }

    @Test("resolveTrexTemplateAndThinking drops stale non-off reasoningEffort when disableThinking=true")
    func resolveTrexTemplateAndThinkingAvoidsDualControlConflict() {
        var params = GenerationParameters(
            temperature: 0.7,
            maxTokens: 64,
            modelOptions: [
                "disableThinking": .bool(true),
                "reasoningEffort": .string("high"),
            ]
        )
        let resolved = ModelRuntime.resolveTrexTemplateAndThinking(parameters: params, toolChoice: nil)
        #expect(resolved.thinking == false)
        #expect(resolved.reasoningEffort == nil)

        // Explicit off effort alongside disableThinking=true is preserved.
        params.modelOptions["reasoningEffort"] = .string("off")
        let resolvedOff = ModelRuntime.resolveTrexTemplateAndThinking(parameters: params, toolChoice: nil)
        #expect(resolvedOff.thinking == false)
        #expect(resolvedOff.reasoningEffort == "off")

        // Explicit reasoningEffort with disableThinking=false is preserved.
        params.modelOptions["disableThinking"] = .bool(false)
        params.modelOptions["reasoningEffort"] = .string("low")
        let resolvedLow = ModelRuntime.resolveTrexTemplateAndThinking(parameters: params, toolChoice: nil)
        #expect(resolvedLow.thinking == true)
        #expect(resolvedLow.reasoningEffort == "low")
    }

    @Test("Wave E2: LocalRuntimeBackendSettings resolvedExpertOffload precedence, clamping, and signatures")
    func waveE2ExpertOffloadSettingsResolutionAndSignatures() {
        let serverAuto = LocalRuntimeBackendSettings(defaultChoice: .trex, trexExpertOffload: .auto)
        #expect(serverAuto.resolvedExpertOffload() == ResolvedTrexExpertOffload(mode: .auto, offloadPercent: nil))

        let serverOn50 = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexExpertOffload: .on,
            trexExpertOffloadPercent: 50
        )
        #expect(serverOn50.resolvedExpertOffload() == ResolvedTrexExpertOffload(mode: .on, offloadPercent: 50))
        #expect(
            serverOn50.resolvedExpertOffload(agentOverride: .init(mode: .off))
                == ResolvedTrexExpertOffload(mode: .off, offloadPercent: 0)
        )
        #expect(
            serverOn50.resolvedExpertOffload(agentOverride: .init(mode: .auto))
                == ResolvedTrexExpertOffload(mode: .auto, offloadPercent: nil)
        )
        #expect(
            serverOn50.resolvedExpertOffload(agentOverride: .init(mode: .on, offloadPercent: nil))
                == ResolvedTrexExpertOffload(mode: .on, offloadPercent: 50)
        )
        #expect(
            serverOn50.resolvedExpertOffload(agentOverride: .init(mode: .on, offloadPercent: 85))
                == ResolvedTrexExpertOffload(mode: .on, offloadPercent: 85)
        )
        // Clamping outside 0...100
        let clamped = LocalRuntimeBackendSettings(trexExpertOffload: .on, trexExpertOffloadPercent: 150)
        #expect(clamped.trexExpertOffloadPercent == 100)
        let clampedLow = LocalRuntimeBackendSettings(trexExpertOffload: .on, trexExpertOffloadPercent: -10)
        #expect(clampedLow.trexExpertOffloadPercent == 0)

        let serverOn80 = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexExpertOffload: .on,
            trexExpertOffloadPercent: 80
        )
        #expect(serverAuto.trexLoadSignature != serverOn50.trexLoadSignature)
        #expect(serverOn50.trexLoadSignature != serverOn80.trexLoadSignature)
        #expect(serverAuto.trexWeightLoadSignature != serverOn50.trexWeightLoadSignature)
        #expect(serverOn50.trexWeightLoadSignature != serverOn80.trexWeightLoadSignature)
    }

    #if canImport(TrexLM)
    @Test("Wave E2: expert offload load config/options, 16GB prefix cache, and load signature")
    func waveE2ExpertOffloadLoadConfigAndSignature() throws {
        let serverAuto = LocalRuntimeBackendSettings(defaultChoice: .trex, trexExpertOffload: .auto)
        let serverOn50 = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            trexExpertOffload: .on,
            trexExpertOffloadPercent: 50
        )

        // 2. makeLoadConfiguration + makeTrexLoadOptions wiring
        let tmpDir = try makeTempDir(prefix: "trex-e2-load-cfg")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let diskRoot = tmpDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: diskRoot, withIntermediateDirectories: true)

        var runtime = VMLXServerRuntimeSettings()
        runtime.cache.prefix.enabled = true
        runtime.cache.pagedKV.enabled = true
        runtime.cache.pagedKV.blockSize = 64
        runtime.cache.blockDisk.enabled = true

        let cfgAuto = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/moe",
            modelName: "moe",
            directory: tmpDir,
            runtimeSettings: runtime,
            backendSettings: serverAuto,
            physicalMemoryBytes: 64 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(cfgAuto.experts == nil)
        #expect(cfgAuto.expertOffloadPercent == nil)
        #expect(cfgAuto.prefixCache?.blockSize == 64)
        #expect(cfgAuto.prefixCache?.stagingMiB == nil)
        #expect(cfgAuto.prefixCache?.queueEntries == nil)

        let cfgOff = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/moe",
            modelName: "moe",
            directory: tmpDir,
            runtimeSettings: runtime,
            backendSettings: serverOn50,
            expertOffloadOverride: .init(mode: .off),
            physicalMemoryBytes: 64 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(cfgOff.experts == .gpu)
        #expect(cfgOff.expertOffloadPercent == 0)
        let optsOff = TrexTextBackend.makeTrexLoadOptions(from: cfgOff, directory: tmpDir)
        #expect(optsOff.experts == .gpu)
        #expect(optsOff.expertOffloadPct == 0)

        let cfgOn70 = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/moe",
            modelName: "moe",
            directory: tmpDir,
            runtimeSettings: runtime,
            backendSettings: serverAuto,
            expertOffloadOverride: .init(mode: .on, offloadPercent: 70),
            physicalMemoryBytes: 64 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot
        )
        #expect(cfgOn70.experts == .ssd(ramGiB: 0))
        #expect(cfgOn70.expertOffloadPercent == 70)
        let optsOn70 = TrexTextBackend.makeTrexLoadOptions(from: cfgOn70, directory: tmpDir)
        #expect(optsOn70.experts == .ssd)
        #expect(optsOn70.expertOffloadPct == 70)
        #expect(optsOn70.expertRamGib == 0)

        // Explicit useMmap = false is preserved as `Optional(false)` rather than `nil`.
        var noMmapCfg = cfgOn70
        noMmapCfg.useMmap = false
        let noMmapOpts = TrexTextBackend.makeTrexLoadOptions(from: noMmapCfg, directory: tmpDir)
        #expect(noMmapOpts.useMmap == false)

        // 3. 16 GB constrained host prefix-cache tuning
        let cfg16GB = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/moe",
            modelName: "moe",
            directory: tmpDir,
            runtimeSettings: runtime,
            backendSettings: serverAuto,
            physicalMemoryBytes: 16 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot,
            estimatedResidentWeightBytesOverride: 8 * 1_073_741_824
        )
        #expect(cfg16GB.prefixCache?.stagingMiB == 64)
        #expect(cfg16GB.prefixCache?.queueEntries == 1)
        #expect((cfg16GB.prefixCache?.ramMiB ?? 999) <= 256)

        // Less than 1.5 GiB headroom zeroes automatic ramMiB on 16 GB hosts
        let cfg16GBTight = TrexTextBackend.makeLoadConfiguration(
            modelId: "org/moe",
            modelName: "moe",
            directory: tmpDir,
            runtimeSettings: runtime,
            backendSettings: serverAuto,
            physicalMemoryBytes: 16 * 1_073_741_824,
            effectiveDiskCacheDir: diskRoot,
            estimatedResidentWeightBytesOverride: 15 * 1_073_741_824
        )
        #expect(cfg16GBTight.prefixCache?.ramMiB == 0)

        // 4. computeLoadSignature includes batch, ramMiB, blockSize, experts, expertOffloadPercent
        let baseSig = TrexTextBackend.computeLoadSignature(
            directory: tmpDir,
            backendWeightSignature: serverAuto.trexWeightLoadSignature,
            prefixCacheSignature: "tiered",
            loadConfiguration: cfgAuto
        )
        var batchChanged = cfgAuto
        batchChanged.batch = !cfgAuto.batch
        #expect(
            TrexTextBackend.computeLoadSignature(
                directory: tmpDir,
                backendWeightSignature: serverAuto.trexWeightLoadSignature,
                prefixCacheSignature: "tiered",
                loadConfiguration: batchChanged
            ) != baseSig
        )
        var blockChanged = cfgAuto
        blockChanged.prefixCache?.blockSize = 128
        #expect(
            TrexTextBackend.computeLoadSignature(
                directory: tmpDir,
                backendWeightSignature: serverAuto.trexWeightLoadSignature,
                prefixCacheSignature: "tiered",
                loadConfiguration: blockChanged
            ) != baseSig
        )
        #expect(
            TrexTextBackend.computeLoadSignature(
                directory: tmpDir,
                backendWeightSignature: serverAuto.trexWeightLoadSignature,
                prefixCacheSignature: "tiered",
                loadConfiguration: cfgOn70
            ) != baseSig
        )
        var pctChanged = cfgOn70
        pctChanged.expertOffloadPercent = 40
        #expect(
            TrexTextBackend.computeLoadSignature(
                directory: tmpDir,
                backendWeightSignature: serverAuto.trexWeightLoadSignature,
                prefixCacheSignature: "tiered",
                loadConfiguration: pctChanged
            )
                != TrexTextBackend.computeLoadSignature(
                    directory: tmpDir,
                    backendWeightSignature: serverAuto.trexWeightLoadSignature,
                    prefixCacheSignature: "tiered",
                    loadConfiguration: cfgOn70
                )
        )
    }

    @Test("Wave E2: resolveCompatibleSpecDraftPath guards .familyDefault, mapSpeculationStats never abuses fallbackReason")
    func waveE2SpecDraftFamilyDefaultAndStatsMapping() throws {
        let targetDir = try makeTempDir(prefix: "trex-e2-target")
        let mismatchDraftDir = try makeTempDir(prefix: "trex-e2-draft-mismatch")
        let matchDraftDir = try makeTempDir(prefix: "trex-e2-draft-match")
        defer {
            try? FileManager.default.removeItem(at: targetDir)
            try? FileManager.default.removeItem(at: mismatchDraftDir)
            try? FileManager.default.removeItem(at: matchDraftDir)
        }
        try Data(#"{"model_type":"qwen3","hidden_size":4096,"vocab_size":151936}"#.utf8)
            .write(to: targetDir.appendingPathComponent("config.json"))
        try Data(#"{"model_type":"dflash","hidden_size":2048,"vocab_size":151936}"#.utf8)
            .write(to: mismatchDraftDir.appendingPathComponent("config.json"))
        try Data(#"{"model_type":"dflash","hidden_size":4096,"vocab_size":151936}"#.utf8)
            .write(to: matchDraftDir.appendingPathComponent("config.json"))

        #expect(
            TrexTextBackend.resolveCompatibleSpecDraftPath(
                globalDraftPath: mismatchDraftDir.path,
                explicitOverride: nil,
                targetDirectory: targetDir,
                mtpMode: .familyDefault,
                speculationOff: false
            ) == nil
        )
        #expect(
            TrexTextBackend.resolveCompatibleSpecDraftPath(
                globalDraftPath: matchDraftDir.path,
                explicitOverride: nil,
                targetDirectory: targetDir,
                mtpMode: .familyDefault,
                speculationOff: false
            ) == matchDraftDir.path
        )

        // mapSpeculationStats must NEVER write proposer into adaptiveFallbackReason
        let rawStats = TrexSpeculationStats(
            proposer: "dspark",
            startHint: 4,
            acceptance: 0.75,
            cycles: 10,
            proposed: 40,
            accepted: 30,
            emitted: 38,
            parkedTokens: 2,
            draftSeconds: 0.05,
            verifySeconds: 0.2,
            cycleSeconds: 0.25,
            draftContextRestored: nil,
            draftContextSkipped: nil,
            draftRebuildTokens: nil,
            draftRebuildMs: nil,
            activeDepth: 3,
            adaptiveDownshifts: 2
        )
        let mapped = try #require(TrexTextBackend.mapSpeculationStats(rawStats))
        #expect(mapped.depth == 4)
        #expect(mapped.activeDepth == 3)
        #expect(mapped.adaptiveDownshifts == 2)
        #expect(mapped.adaptiveFallbackReason == nil)

        // mapTrexEvent forwards reasoningTokens, prefillTokensPerSecond, and durations
        let completion = TrexCompletionInfo(
            promptTokens: 120,
            generationTokens: 48,
            finishReason: .stop,
            promptTimeSeconds: 0.25,
            generationTimeSeconds: 1.2,
            prefillSeconds: 0.15,
            cachedTokens: 20,
            cacheTier: "ram",
            cacheRestoreMs: 4.5,
            cacheBytesRead: 1024,
            cacheBytesWritten: 2048,
            speculation: rawStats,
            unclosedReasoning: false,
            reasoningBudgetApplied: false,
            receiptJson: "{}",
            choicePriorsJson: nil,
            reasoningTokens: 19,
            prefillTokensPerSecond: 666.7
        )
        let events = TrexTextBackend.mapTrexEvent(.info(info: completion))
        let meta = events.compactMap { ev -> LocalCompletionMetadata? in
            if case .completionMetadata(let m) = ev { return m }
            return nil
        }.first
        #expect(meta?.reasoningTokens == 19)
        #expect(meta?.promptTokensPerSecond == 666.7)
        #expect(meta?.promptDurationSeconds == 0.25)
        #expect(meta?.prefillDurationSeconds == 0.15)
        #expect(meta?.generationDurationSeconds == 1.2)
    }
    #endif

    @Test("Wave E2: partial-% resident weight estimate, implicit topP gating, full tool list, and bridge forwarding")
    func waveE2AdmissionSamplingToolsAndBridgeContracts() async throws {
        let gib: UInt64 = 1_073_741_824
        let mib: UInt64 = 1_048_576
        let fakeDir = URL(fileURLWithPath: "/tmp/trex-e2-partial-offload")

        let offloadableMoE = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3_moe",
            format: .jang,
            supportedEngines: [.trex],
            totalWeightBytes: 100 * gib,
            gpuResidentWeightBytes: 100 * gib,
            ssdResidentBytes: 0,
            routedExpertBytes: 80 * gib,
            isMoE: true,
            supportsExpertOffload: true,
            expertStagingBytes: 768 * mib
        )
        let nonOffloadableMoE = LocalBundleInspection(
            directory: fakeDir,
            modelType: "qwen3_moe",
            format: .gguf,
            supportedEngines: [.trex],
            totalWeightBytes: 100 * gib,
            gpuResidentWeightBytes: 100 * gib,
            ssdResidentBytes: 0,
            routedExpertBytes: 80 * gib,
            isMoE: true,
            supportsExpertOffload: false,
            expertStagingBytes: 768 * mib
        )
        let autoBackend = LocalRuntimeBackendSettings(defaultChoice: .trex, trexMemory: .auto)

        // 50% offload subtracts 40 GiB and adds max(expertStagingBytes=768MiB, min(40GiB, 512MiB)) = 768 MiB
        let halfBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe",
            modelName: "moe",
            directory: fakeDir,
            engine: .trex,
            backendSettings: autoBackend,
            expertOffloadOverride: .init(mode: .on, offloadPercent: 50),
            inspectionOverride: offloadableMoE
        )
        #expect(halfBytes == 60 * gib + 768 * mib)

        // 0% offload keeps all weights resident with zero staging overhead
        let zeroBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe",
            modelName: "moe",
            directory: fakeDir,
            engine: .trex,
            backendSettings: autoBackend,
            expertOffloadOverride: .init(mode: .on, offloadPercent: 0),
            inspectionOverride: offloadableMoE
        )
        #expect(zeroBytes == 100 * gib)

        // supportsExpertOffload == false NEVER subtracts routedExpertBytes
        let unsupportedBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe",
            modelName: "moe",
            directory: fakeDir,
            engine: .trex,
            backendSettings: LocalRuntimeBackendSettings(defaultChoice: .trex, trexMemory: .ssd),
            expertOffloadOverride: .init(mode: .on, offloadPercent: 100),
            inspectionOverride: nonOffloadableMoE
        )
        #expect(unsupportedBytes == 100 * gib)

        // Explicit .off override prevents subtraction even when server trexMemory == .ssd
        let explicitOffBytes = ModelRuntime.engineAwareResidentWeightBytes(
            modelId: "org/moe",
            modelName: "moe",
            directory: fakeDir,
            engine: .trex,
            backendSettings: LocalRuntimeBackendSettings(defaultChoice: .trex, trexMemory: .ssd),
            expertOffloadOverride: .init(mode: .off),
            inspectionOverride: offloadableMoE
        )
        #expect(explicitOffBytes == 100 * gib)

        // resolveTrexSampling gates topPOverride on !samplingParametersAreImplicit
        let implicitParams = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            topPOverride: 0.9,
            samplingParametersAreImplicit: true
        )
        let implicitResolved = ModelRuntime.resolveTrexSampling(
            parameters: implicitParams,
            runtimeDefaults: VMLXServerGenerationDefaults()
        )
        #expect(implicitResolved.temperature == nil)
        #expect(implicitResolved.topP == nil)

        let explicitParams = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            topPOverride: 0.9,
            samplingParametersAreImplicit: false
        )
        let explicitResolved = ModelRuntime.resolveTrexSampling(
            parameters: explicitParams,
            runtimeDefaults: VMLXServerGenerationDefaults()
        )
        #expect(explicitResolved.temperature == 0.7)
        #expect(explicitResolved.topP == 0.9)

        // makeTrexTools retains full tool list on .function(name)
        let toolA = Tool(
            type: "function",
            function: ToolFunction(name: "alpha", description: "A", parameters: nil)
        )
        let toolB = Tool(
            type: "function",
            function: ToolFunction(name: "beta", description: "B", parameters: nil)
        )
        let forcedTools = ModelRuntime.makeTrexTools(
            tools: [toolA, toolB],
            toolChoice: .function(ToolChoiceOption.FunctionName(type: "function", function: .init(name: "beta")))
        )
        #expect(forcedTools?.count == 2)
        #expect(ModelRuntime.makeTrexTools(tools: [toolA, toolB], toolChoice: ToolChoiceOption.none) == nil)

        // makeLocalChatMessages forwards tool name and strips media from system/assistant
        var toolMsg = ChatMessage(role: "tool", content: "42", tool_calls: nil, tool_call_id: "call_1")
        toolMsg.name = "calc"
        let sysWithImage = ChatMessage(role: "system", text: "sys", imageData: [Data([0x89, 0x50])])
        let userWithImage = ChatMessage(role: "user", text: "usr", imageData: [Data([0x89, 0x50])])
        let converted = try ModelRuntime.makeLocalChatMessages(
            [sysWithImage, userWithImage, toolMsg],
            preserveStructuredToolHistory: true
        )
        #expect(converted[0].role == .system && converted[0].mediaAttachments.isEmpty)
        #expect(converted[1].role == .user && converted[1].mediaAttachments.count == 1)
        #expect(converted[2].role == .tool && converted[2].name == "calc" && converted[2].toolCallId == "call_1")

        // bridgeToolEventStream forwards .logprobs, .reasoningBudget, .completionMetadata
        let (eventStream, cont) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        let lpItem = LocalStreamTokenLogprob(tokenId: 7, token: "hi", logprob: -0.1)
        let budgetReport = ReasoningBudgetReport(requestedTokens: 256, applied: true)
        let meta = LocalCompletionMetadata(reasoningTokens: 12, promptTokensPerSecond: 500.0)
        cont.yield(.logprobs([lpItem]))
        cont.yield(.reasoningBudget(budgetReport))
        cont.yield(.completionMetadata(meta))
        cont.yield(.tokens("ok"))
        cont.yield(
            .completionInfo(
                tokenCount: 1,
                tokensPerSecond: 50,
                unclosedReasoning: false,
                stopReason: "stop",
                promptTokensPerSecond: 500,
                mtp: nil
            )
        )
        cont.finish()

        var sawLogprobs = false
        var sawBudget = false
        var sawMeta = false
        for try await delta in ModelRuntime.bridgeToolEventStream(eventStream) {
            if let decoded = StreamingLogprobsHint.decode(delta), decoded == [lpItem] { sawLogprobs = true }
            if let decoded = StreamingReasoningBudgetHint.decode(delta), decoded == budgetReport { sawBudget = true }
            if let decoded = StreamingCompletionMetadataHint.decode(delta), decoded == meta { sawMeta = true }
        }
        #expect(sawLogprobs)
        #expect(sawBudget)
        #expect(sawMeta)
    }

    #if canImport(TrexLM)
    @Test("Wave E2: standalone applyChatTemplate preserves enable_thinking and reasoning_effort")
    func waveE2ApplyChatTemplatePreservesThinkingAndEffort() async throws {
        let tmpDir = try makeTempDir(prefix: "trex-e2-template")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try writeMinimalTokenizerJSON(at: tmpDir.appendingPathComponent("tokenizer.json"))
        let tokenizerConfig = #"""
        {
          "bos_token": "<s>",
          "eos_token": "</s>",
          "chat_template": "{% for m in messages %}{{ m['role'] }}:{{ m['content'] }}\n{% endfor %}think={{ enable_thinking|default('unset') }} effort={{ reasoning_effort|default('unset') }}"
        }
        """#
        try Data(tokenizerConfig.utf8).write(to: tmpDir.appendingPathComponent("tokenizer_config.json"))

        let req = LocalChatTemplateRequest(
            modelName: "wave-e2-template-model",
            directory: tmpDir,
            messages: [LocalChatMessage(role: .user, content: "hello")],
            templateContext: [
                "enable_thinking": .bool(false),
                "reasoning_effort": .string("high"),
            ],
            addGenerationPrompt: true
        )
        let rendered = try await TrexTextBackend.shared.applyChatTemplate(req)
        #expect(rendered.contains("think=false") || rendered.contains("think=False"))
        #expect(rendered.contains("effort=high"))
    }
    #endif
}

/// Minimal in-memory `LocalTextBackend` stub for verifying `ModelRuntime` TREX
/// residency, ownership, alias lookup, and `keepCacheInRAMOverride` contracts
/// without allocating GPU memory or loading real weights.
private actor StubTrexResidencyBackend: LocalTextBackend {
    nonisolated var engine: LocalInferenceEngine { .trex }
    private var residents: Set<String> = []
    private(set) var lastLoadRequest: LocalModelLoadRequest?

    func load(
        _ request: LocalModelLoadRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LocalLoadedModelInfo {
        lastLoadRequest = request
        residents.insert(request.modelName)
        return LocalLoadedModelInfo(
            modelId: request.modelId,
            modelName: request.modelName,
            directory: request.directory,
            residentWeightBytes: 1_048_576
        )
    }

    func generate(_ request: LocalGenerationRequest) async throws -> ModelRuntimeEventStream {
        residents.insert(request.modelName)
        let (stream, cont) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        cont.finish()
        return ModelRuntimeEventStream(events: stream, waitForProducerDrain: {})
    }

    func probeNextToken(_ request: LocalNextTokenProbeRequest) async throws -> LocalNextTokenProbeResult {
        LocalNextTokenProbeResult(promptTokenCount: 1, topTokens: [])
    }

    func probeChoice(_ request: LocalChoiceProbeRequest) async throws -> LocalChoiceProbeResult {
        LocalChoiceProbeResult(promptTokenCount: 1, scores: [], bestIndex: nil)
    }

    func tokenize(modelName: String, text: String, addSpecialTokens: Bool) async throws -> [Int] { [] }
    func applyChatTemplate(_ request: LocalChatTemplateRequest) async throws -> String { "" }
    func cacheUsage(modelName: String?) async -> LocalPrefixCacheUsage { LocalPrefixCacheUsage() }
    func memoryTelemetry(modelName: String?) async -> LocalMemoryTelemetry { LocalMemoryTelemetry() }
    func cacheTopology(modelName: String) async -> LocalCacheTopologySnapshot? { nil }
    func clearPrefixCache(modelName: String?, scope: LocalPrefixCacheClearScope) async throws {}
    @discardableResult
    func evictRamForPressure(targetFreeBytes: UInt64?) async -> UInt64 { 0 }
    func setProtectedChains(_ chainIds: Set<String>) async {}
    func updateDiskQuota(budgetBytes: UInt64, directory: URL?) async {}
    func updateMaxBatchSize(_ maxBatchSize: Int, modelName: String?) async {}
    func setSpeculationEnabled(_ enabled: Bool, modelName: String?) async {}
    func cancel(modelName: String?) async {}
    @discardableResult
    func unload(modelName: String) async -> Bool { residents.remove(modelName) != nil }
    func unloadAll() async { residents.removeAll() }
    func residentModelNames() async -> [String] { residents.sorted() }
    func shutdown() async { residents.removeAll() }
}
