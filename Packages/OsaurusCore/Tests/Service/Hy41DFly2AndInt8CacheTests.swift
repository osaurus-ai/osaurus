//
//  Hy41DFly2AndInt8CacheTests.swift
//  OsaurusCoreTests
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct Hy41DFly2AndInt8CacheTests {

    private func makeHy41Fixture(includeDFly2: Bool = true) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hy41-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let config: [String: Any] = [
            "model_type": "hy_v4_flash",
            "architectures": ["HyV4FlashForCausalLM"],
            "num_hidden_layers": 42,
            "hidden_size": 3072,
            "vocab_size": 131072,
        ]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: dir.appendingPathComponent("config.json"))

        let jangConfig: [String: Any] = [
            "format": "jang",
            "quantization": ["profile": "JANG_4M"],
            "capabilities": [
                "family": "hy_v4_flash",
                "reasoning_parser": "qwen3",
                "tool_parser": "hunyuan",
                "reasoning_toggle": true,
            ],
        ]
        try JSONSerialization.data(withJSONObject: jangConfig)
            .write(to: dir.appendingPathComponent("jang_config.json"))

        let template = """
            {% if not reasoning_effort is defined %}{% set reasoning_effort = 'high' %}{% endif %}
            {% if reasoning_effort not in ['no_think', 'high'] %}
            {{ raise_exception('Invalid reasoning_effort') }}
            {% endif %}
            {% if reasoning_effort == 'high' %}<think:opensource>{% else %}<think:opensource></think:opensource>{% endif %}
            """
        try template.write(
            to: dir.appendingPathComponent("chat_template.jinja"),
            atomically: true,
            encoding: .utf8
        )

        var weightMap: [String: String] = [
            "model.embed_tokens.weight": "model-00001-of-00049.safetensors"
        ]
        if includeDFly2 {
            weightMap["model.dfly_layers.0.input_layernorm.weight"] = "model-00049-of-00049.safetensors"
            weightMap["model.dfly_layers.0.self_attn.q_a_proj.weight"] = "model-00049-of-00049.safetensors"
            weightMap["model.dfly_layers.logit_correction.weight"] = "model-00049-of-00049.safetensors"
        }
        let index: [String: Any] = ["weight_map": weightMap]
        try JSONSerialization.data(withJSONObject: index)
            .write(to: dir.appendingPathComponent("model.safetensors.index.json"))

        return dir
    }

    @Test("Hy4.1 detects thinking capability, high default, and no_think/high template kwargs")
    func hy41ReasoningDetectionAndDispatch() throws {
        let dir = try makeHy41Fixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let capability = LocalReasoningCapability.detect(at: dir)
        #expect(capability.supportsThinking)
        #expect(capability.defaultThinkingOn)

        let template = try String(contentsOf: dir.appendingPathComponent("chat_template.jinja"), encoding: .utf8)
        let templateDecl = try #require(DeclaredReasoningEffort.templateDerivedDeclaration(template: template))
        switch templateDecl.control {
        case .levels(let levels, let defaultLevel):
            #expect(levels.contains("high"))
            #expect(defaultLevel == "high")
        case .modeKwargs(let levels, let defaultLevel, let kwargs):
            #expect(levels.contains("high"))
            #expect(defaultLevel == "high")
            #expect(kwargs["none"]?["reasoning_effort"] == .string("no_think"))
            #expect(kwargs["high"]?["reasoning_effort"] == .string("high"))
        default:
            Issue.record("Expected template-derived effort control, got \(String(describing: templateDecl.control))")
        }

        let modelName = "lyber-ai/Hy4.1-flash-UNCENSORED-JANG_4M"
        #expect(Hy4ReasoningProfile.matches(modelId: modelName))
        #expect(Hy4ReasoningProfile.matches(modelId: "dealignai/Hy4.1-flash-UNCENSORED-JANGH2"))
        #expect(!MLXBatchAdapter.shouldEnableCompiledBatchDecode(modelName: modelName, maxBatchSize: 1))

        // Cold-path fallback via Hy4ReasoningProfile without mutating global testDeclarationOverride.

        for offEffort in ["none", "off", "no_think"] {
            let ctx = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 128,
                    modelOptions: ["reasoningEffort": .string(offEffort)]
                ),
                modelName: modelName
            )
            #expect(ctx["reasoning_effort"] as? String == "no_think")
            #expect(ctx["enable_thinking"] == nil)
        }

        let disableCtx = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 128,
                modelOptions: ["disableThinking": .bool(true)]
            ),
            modelName: modelName
        )
        #expect(disableCtx["reasoning_effort"] as? String == "no_think")
        #expect(disableCtx["enable_thinking"] == nil)

        for onEffort in ["high", "medium", "low"] {
            let ctx = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 128,
                    modelOptions: ["reasoningEffort": .string(onEffort)]
                ),
                modelName: modelName
            )
            #expect(ctx["reasoning_effort"] as? String == "high")
            #expect(ctx["enable_thinking"] == nil)
        }
    }

    @Test("Hy4.1 fast-path DFly2 detection and describeDraftStrategy report dfly2")
    func hy41DFly2FastPathDetectionAndTelemetryLabel() throws {
        let dir = try makeHy41Fixture(includeDFly2: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = try #require(
            ModelRuntime.inspectLoadingModelMTP(name: "Hy4.1-flash-UNCENSORED-JANG_4M", directory: dir)
        )
        #expect(status.speculationAvailable)
        #expect(status.familyDefaultOn)
        #expect(status.speculationMethodBadge == "DFly 2")
        #expect(ModelRuntime.describeDraftStrategy(.dspark(drafterPath: dir)) == "dfly2")

        let noDFly = try makeHy41Fixture(includeDFly2: false)
        defer { try? FileManager.default.removeItem(at: noDFly) }
        #expect(ModelRuntime.describeDraftStrategy(.dspark(drafterPath: noDFly)) == "dspark")
    }

    @Test("AgentGenerationReasoningChoices and ModelOptionsSnapshot accept no_think and expose DFly 2 badge")
    @MainActor
    func agentChoicesAndModelOptionsSnapshotDFly2() throws {
        let caps = ModelReasoningCapabilities(
            levels: [
                .init(id: "none"),
                .init(id: "high"),
            ],
            defaultLevelId: "high"
        )
        let choices = AgentGenerationReasoningChoices(
            modelID: "Hy4.1-flash-UNCENSORED-JANGH2",
            efforts: caps,
            supportsThinking: false,
            speculation: nil
        )
        #expect(choices.reasoningIssue(settings: AgentGenerationSettings(reasoningEffort: "none")) == nil)
        #expect(choices.reasoningIssue(settings: AgentGenerationSettings(reasoningEffort: "off")) == nil)
        #expect(choices.reasoningIssue(settings: AgentGenerationSettings(reasoningEffort: "no_think")) == nil)
        #expect(choices.reasoningIssue(settings: AgentGenerationSettings(reasoningEffort: "high")) == nil)
        #expect(choices.reasoningIssue(settings: AgentGenerationSettings(reasoningEffort: "low")) == .effort("low"))

        let snapshot = ModelOptionsSnapshot.make(
            for: "Hy4.1-flash-UNCENSORED-JANGH2",
            nativeMTP: .init(blocked: false, familyDefaultOn: true, methodBadge: "DFly 2")
        )
        let specOption = try #require(snapshot.options.first { $0.id == ModelOptionsSnapshot.nativeMTPOptionId })
        #expect(specOption.label.contains("DFly 2"))
        #expect(specOption.selected == "auto")
    }

    @Test("OpenAI ChatCompletionRequest decodes local speculative_decoding and keep_cache_in_ram without leaking on encode")
    func chatCompletionRequestLocalRuntimeControls() throws {
        let json = """
            {
              "model": "Hy4.1-flash-UNCENSORED-JANG_4M",
              "messages": [{"role": "user", "content": "hi"}],
              "speculative_decoding": false,
              "keep_cache_in_ram": true
            }
            """
        let req = try JSONDecoder().decode(ChatCompletionRequest.self, from: Data(json.utf8))
        #expect(req.inferenceContext.speculativeDecoding == false)
        #expect(req.inferenceContext.keepCacheInRAM == true)

        let reencoded = try JSONEncoder().encode(req)
        let dict = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(dict["speculative_decoding"] == nil)
        #expect(dict["keep_cache_in_ram"] == nil)
    }

    @Test("ServerRuntimeSettingsStore v5 migration upgrades untouched liveKVCodec none to engineSelected while preserving native FP16")
    @MainActor
    func liveKVCodecInt8DefaultMigration() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("server-runtime-v5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let previousOverride = ServerRuntimeSettingsStore.overrideDirectory
        ServerRuntimeSettingsStore.overrideDirectory = dir
        defer {
            ServerRuntimeSettingsStore.overrideDirectory = previousOverride
            ServerRuntimeSettingsStore.invalidateSnapshot()
        }

        // Write a legacy config with liveKVCodec == .none and all earlier migration markers present
        var legacy = VMLXServerRuntimeSettings()
        legacy.cache.liveKVCodec = .none
        try JSONEncoder().encode(legacy).write(
            to: dir.appendingPathComponent("server-runtime.json"),
            options: .atomic
        )
        for marker in [
            ".server-runtime-ssd-l2-default-v1-migrated",
            ".server-runtime-ssd-l2-default-v2-migrated",
            ".server-runtime-memory-safety-default-v3-migrated",
            ".server-runtime-memory-safety-cache-defaults-v4-migrated",
        ] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(marker).path, contents: Data())
        }
        ServerRuntimeSettingsStore.invalidateSnapshot()

        let migrated = try #require(ServerRuntimeSettingsStore.load())
        #expect(migrated.cache.liveKVCodec == .engineSelected)
        #expect(
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(".server-runtime-live-kv-codec-int8-default-v5-migrated").path
            )
        )

        // Explicit .native (FP16) must never be clobbered even on a fresh v5 migration
        let dirFP16 = FileManager.default.temporaryDirectory
            .appendingPathComponent("server-runtime-v5-fp16-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirFP16, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirFP16) }

        ServerRuntimeSettingsStore.overrideDirectory = dirFP16
        var explicitFP16 = VMLXServerRuntimeSettings()
        explicitFP16.cache.liveKVCodec = .native
        try JSONEncoder().encode(explicitFP16).write(
            to: dirFP16.appendingPathComponent("server-runtime.json"),
            options: .atomic
        )
        for marker in [
            ".server-runtime-ssd-l2-default-v1-migrated",
            ".server-runtime-ssd-l2-default-v2-migrated",
            ".server-runtime-memory-safety-default-v3-migrated",
            ".server-runtime-memory-safety-cache-defaults-v4-migrated",
        ] {
            FileManager.default.createFile(atPath: dirFP16.appendingPathComponent(marker).path, contents: Data())
        }
        ServerRuntimeSettingsStore.invalidateSnapshot()

        let preserved = try #require(ServerRuntimeSettingsStore.load())
        #expect(preserved.cache.liveKVCodec == .native)
    }

    @Test("Ling-3.3 fast-path DSpark detection, array layer_group_size compressed-MLA KV headroom, and thinking capability")
    func ling33DSparkFastPathAndCompressedMLAKVHeadroom() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ling33-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pattern = (0 ..< 72).map { ($0 + 1) % 8 == 0 ? 0 : 1 }
        let config: [String: Any] = [
            "model_type": "bailing_moe_v3_vl",
            "text_config": [
                "model_type": "bailing_hybrid",
                "hidden_size": 4096,
                "num_hidden_layers": 72,
                "num_attention_heads": 64,
                "num_key_value_heads": 64,
                "head_dim": 128,
                "kv_lora_rank": 512,
                "qk_nope_head_dim": 128,
                "qk_rope_head_dim": 64,
                "v_head_dim": 128,
                "layer_group_size": pattern,
                "index_compress_ratio": 4,
                "index_head_dim": 128,
                "index_topk": 2048,
                "short_conv_kernel_size": 4,
            ],
        ]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: dir.appendingPathComponent("config.json"))

        let template = """
            {%- if enable_thinking is not defined %}{%- set enable_thinking = true %}{%- endif %}
            {%- if add_generation_prompt %}{{- '<role>ASSISTANT</role>' }}{%- if enable_thinking %}{{- '\\n<think>' }}{%- else %}{{- '\\n<think></think>' }}{%- endif %}{%- endif %}
            """
        try template.write(
            to: dir.appendingPathComponent("chat_template.jinja"),
            atomically: true,
            encoding: .utf8
        )

        let dsparkDir = dir.appendingPathComponent("dspark", isDirectory: true)
        try FileManager.default.createDirectory(at: dsparkDir, withIntermediateDirectories: true)
        try Data([0]).write(to: dsparkDir.appendingPathComponent("dspark.safetensors"))
        try JSONSerialization.data(withJSONObject: ["num_hidden_layers": 3])
            .write(to: dsparkDir.appendingPathComponent("dspark_config.json"))

        // No main shards needed — fast path must detect DSpark from `dspark/` alone without scanning 21 shards.
        let status = try #require(
            ModelRuntime.inspectLoadingModelMTP(
                name: "dealignai/Ling-3.3-flash-UNCENSORED-JANGT1.5",
                directory: dir
            )
        )
        #expect(status.bundledDSpark)
        #expect(!status.bundledDFly2)
        #expect(status.speculationAvailable)
        #expect(status.familyDefaultOn)
        #expect(status.speculationMethodBadge == "DSpark")
        #expect(ModelRuntime.describeDraftStrategy(.dspark(drafterPath: dsparkDir)) == "dspark")

        // Compressed latent CSA MLA + 63 KDA states at 64K must stay well under 2 GiB (not 193 GiB!).
        let headroom64K = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 107 * 1024 * 1024 * 1024,
            modelDirectory: dir,
            modelName: "dealignai/Ling-3.3-flash-UNCENSORED-JANGT1.5",
            kvRetentionCap: 65536
        )
        #expect(headroom64K > 512 * 1024 * 1024)
        #expect(headroom64K < 2 * 1024 * 1024 * 1024)

        let cap = LocalReasoningCapability.detect(at: dir)
        #expect(cap.supportsThinking)
        #expect(cap.hasEnableThinkingKwarg)
        #expect(cap.defaultThinkingOn)
        #expect(cap.templateInjectsThinkTag)
        #expect(!MLXBatchAdapter.shouldEnableCompiledBatchDecode(
            modelName: "dealignai/Ling-3.3-flash-UNCENSORED-JANGT1.5",
            maxBatchSize: 1
        ))
    }
}
