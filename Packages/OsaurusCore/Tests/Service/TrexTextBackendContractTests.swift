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
            chatContextLengthCap: 65_536,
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
        #expect(config16GB.prefillChunk == 1024)
        #expect(config16GB.loadVision == true)
        #expect(config16GB.loadAudio == true)
        #expect(config16GB.contextLengthCap == 65_536)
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
        #expect(ssdCfg.prefixCache?.ssdMaxPct == 30.0)
        #expect(ssdCfg.loadVision == false)
        #expect(ssdCfg.loadAudio == false)

        // Legacy explicit GB SSD quota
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
        #expect(gbCfg.kvQuant == "q8")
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
        #expect(prefillEvents[0].detail == "ssd")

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
        #expect(unwrapped.4 == 4096.0)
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
    #endif
}
