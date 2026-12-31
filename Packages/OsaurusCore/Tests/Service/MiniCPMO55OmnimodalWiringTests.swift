//
//  MiniCPMO55OmnimodalWiringTests.swift
//  OsaurusCoreTests
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct MiniCPMO55OmnimodalWiringTests {

    private func writeMinimalSafetensors(at url: URL, tensors: [(name: String, dtype: String, shape: [Int])]) throws {
        var header: [String: Any] = [:]
        var offset: UInt64 = 0
        for t in tensors {
            let elemBytes: UInt64 = (t.dtype == "F32") ? 4 : 2
            let count = t.shape.reduce(UInt64(1)) { $0 * UInt64($1) }
            let nbytes = count * elemBytes
            header[t.name] = [
                "dtype": t.dtype,
                "shape": t.shape,
                "data_offsets": [offset, offset + nbytes],
            ]
            offset += nbytes
        }
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var fileData = Data()
        var headerLen = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLen) { fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(Data(count: Int(offset)))
        try fileData.write(to: url)
    }

    private func makeMiniCPMO55Fixture(includeDSpark: Bool = true, includeAudio: Bool = true) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("minicpmo55-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var config: [String: Any] = [
            "model_type": "minicpmo",
            "architectures": ["MiniCPMO"],
            "num_hidden_layers": 4,
            "hidden_size": 16,
            "vocab_size": 32,
            "vision_config": [
                "num_hidden_layers": 2,
                "hidden_size": 16,
                "patch_size": 14,
            ],
        ]
        if includeAudio {
            config["audio_config"] = [
                "encoder_layers": 2,
                "d_model": 1024,
                "num_mel_bins": 80,
            ]
        }
        try JSONSerialization.data(withJSONObject: config)
            .write(to: dir.appendingPathComponent("config.json"))

        let preproc: [String: Any] = [
            "processor_class": "MiniCPMOProcessor",
            "image_processor_type": "MiniCPMVImageProcessor",
            "patch_size": 14,
            "max_slice_nums": 9,
        ]
        try JSONSerialization.data(withJSONObject: preproc)
            .write(to: dir.appendingPathComponent("preprocessor_config.json"))

        let jangConfig: [String: Any] = [
            "version": 2,
            "format": "jangtq2",
            "format_version": "2.7",
            "profile": "JANGH2",
            "capabilities": [
                "family": "minicpmo",
                "cache_type": "hybrid",
                "has_vision": true,
                "has_video": true,
                "has_audio": includeAudio,
                "supports_tools": true,
                "tool_parser": "qwen",
                "supports_thinking": true,
                "default_reasoning": "off",
                "draft_strategy": "dspark",
            ],
        ]
        try JSONSerialization.data(withJSONObject: jangConfig)
            .write(to: dir.appendingPathComponent("jang_config.json"))

        let template = """
            {%- for message in messages -%}
            <|im_start|>{{ message.role }}
            {{ message.content }}<|im_end|>
            {%- endfor -%}
            {%- if add_generation_prompt -%}
            <|im_start|>assistant
            {%- if enable_thinking is defined and enable_thinking is true -%}
            <think>
            {%- else -%}
            <think>

            </think>

            {%- endif -%}
            {%- endif -%}
            """
        try template.write(
            to: dir.appendingPathComponent("chat_template.jinja"),
            atomically: true,
            encoding: .utf8)

        var tensors: [(String, String, [Int])] = [
            ("vpm.embeddings.patch_embedding.weight", "BF16", [16, 3, 14, 14]),
            ("vpm.encoder.layers.0.layer_norm1.weight", "BF16", [16]),
            ("vpm.encoder.layers.1.layer_norm1.weight", "BF16", [16]),
            ("merger.mlp.0.linear_1.weight", "BF16", [16, 16]),
            ("llm.lm_head.weight", "BF16", [16, 16]),
        ]
        if includeAudio {
            tensors.append(contentsOf: [
                ("apm.conv1.weight", "BF16", [16, 80, 3]),
                ("apm.conv2.weight", "BF16", [16, 16, 3]),
                ("apm.layers.0.self_attn.q_proj.weight", "BF16", [16, 16]),
                ("apm.layers.1.self_attn.q_proj.weight", "BF16", [16, 16]),
                ("audio_projection_layer.linear1.weight", "BF16", [16, 16]),
            ])
        }
        try writeMinimalSafetensors(at: dir.appendingPathComponent("model.safetensors"), tensors: tensors)

        if includeDSpark {
            let dsparkDir = dir.appendingPathComponent("dspark", isDirectory: true)
            try FileManager.default.createDirectory(at: dsparkDir, withIntermediateDirectories: true)
            let dsparkConfig: [String: Any] = [
                "architectures": ["Qwen3DSparkModel"],
                "block_size": 15,
                "vocab_size": 32,
                "hidden_size": 16,
                "intermediate_size": 32,
                "num_attention_heads": 2,
                "num_key_value_heads": 2,
                "head_dim": 8,
                "num_hidden_layers": 1,
                "num_target_layers": 4,
                "dflash_config": [
                    "projector_type": "dspark",
                    "markov_rank": 4,
                    "mask_token_id": 31,
                    "target_layer_ids": [1, 3],
                    "enable_confidence_head": true,
                ],
            ]
            try JSONSerialization.data(withJSONObject: dsparkConfig)
                .write(to: dsparkDir.appendingPathComponent("config.json"))
            try writeMinimalSafetensors(
                at: dsparkDir.appendingPathComponent("model.safetensors"),
                tensors: [
                    ("norm.weight", "BF16", [16]),
                    ("hidden_norm.weight", "BF16", [16]),
                    ("fc.weight", "BF16", [16, 32]),
                    ("markov_head.markov_w1.weight", "BF16", [32, 4]),
                    ("markov_head.markov_w2.weight", "BF16", [32, 4]),
                    ("confidence_head.proj.weight", "BF16", [1, 20]),
                    ("confidence_head.proj.bias", "BF16", [1]),
                    ("layers.0.self_attn.q_proj.weight", "BF16", [16, 16]),
                    ("layers.0.self_attn.k_proj.weight", "BF16", [16, 16]),
                    ("layers.0.self_attn.v_proj.weight", "BF16", [16, 16]),
                    ("layers.0.self_attn.o_proj.weight", "BF16", [16, 16]),
                    ("layers.0.self_attn.q_norm.weight", "BF16", [8]),
                    ("layers.0.self_attn.k_norm.weight", "BF16", [8]),
                    ("layers.0.input_layernorm.weight", "BF16", [16]),
                    ("layers.0.post_attention_layernorm.weight", "BF16", [16]),
                    ("layers.0.mlp.gate_proj.weight", "BF16", [32, 16]),
                    ("layers.0.mlp.up_proj.weight", "BF16", [32, 16]),
                    ("layers.0.mlp.down_proj.weight", "BF16", [16, 32]),
                ])
        }

        return dir
    }

    @Test func miniCPMO55OmnimodalCapabilitiesAndDSparkAndReasoningDetection() throws {
        let dir = try makeMiniCPMO55Fixture(includeDSpark: true, includeAudio: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let evidence = LocalVisionEvidence.inspect(dir, refresh: true)
        #expect(evidence.modelType == "minicpmo")
        #expect(evidence.hasVision)
        #expect(evidence.hasNativeVideo)
        #expect(evidence.hasAudioTensors)

        let caps = ModelMediaCapabilities.from(directory: dir, modelId: "OsaurusAI/MiniCPM-o-5.5-JANGH2")
        #expect(caps.supportsImage)
        #expect(caps.supportsVideo)
        #expect(caps.supportsAudio)

        let mtpStatus = try #require(
            ModelRuntime.inspectLoadingModelMTP(name: "MiniCPM-o-5.5-JANGH2", directory: dir))
        #expect(mtpStatus.bundledDSpark)
        #expect(mtpStatus.bundledDFlash2)
        #expect(mtpStatus.speculationAvailable)
        #expect(!mtpStatus.speculationBlocked)
        #expect(mtpStatus.speculationMethodBadge == "DSpark")
        #expect(mtpStatus.speculationCapabilityDescription == "Bundled DSpark drafter detected")

        #expect(ModelRuntime.isKnownHybridModel(name: "OsaurusAI/MiniCPM-o-5.5-JANGH2"))

        let reasoning = LocalReasoningCapability.detect(at: dir)
        #expect(reasoning.supportsThinking)
        #expect(reasoning.hasEnableThinkingKwarg)
        #expect(!reasoning.defaultThinkingOn)

        // Chat Model Selector & Advanced Agent Configuration both use ModelProfileRegistry
        // and AgentGenerationReasoningChoices to render Thinking (default Off) + DSpark Adaptive.
        let modelId = "OsaurusAI/MiniCPM-o-5.5-JANGH2"
        #expect(ModelProfileRegistry.profile(for: modelId) == MiniCPMOThinkingProfile.self)
        #expect(ModelProfileRegistry.defaults(for: modelId)["disableThinking"] == .bool(true))
        let choices = AgentGenerationReasoningChoices.resolved(
            modelID: modelId,
            localCapability: reasoning,
            efforts: ModelProfileRegistry.reasoningCapabilities(for: modelId),
            options: ModelProfileRegistry.options(for: modelId),
            isLocal: true)
        #expect(choices.supportsThinking)
        #expect(choices.showsThinkingControl)

        let info = try #require(ModelInfo.load(from: dir, modelId: modelId))
        #expect(info.capabilities.contains("vision"))
        #expect(info.capabilities.contains("video"))
        #expect(info.capabilities.contains("audio"))
        #expect(info.capabilities.contains("thinking"))
    }

    @Test func openAIMessageContentPartDecodesAudioUrlDataURI() throws {
        let jsonObject = """
        {"type":"audio_url","audio_url":{"url":"data:audio/x-wav;base64,UklGRg=="}}
        """
        let decodedObj = try JSONDecoder().decode(MessageContentPart.self, from: Data(jsonObject.utf8))
        if case .audioInput(let data, let format) = decodedObj {
            #expect(data == "UklGRg==")
            #expect(format == "wav")
        } else {
            Issue.record("Expected .audioInput for object audio_url, got \(decodedObj)")
        }

        let jsonString = """
        {"type":"audio_url","audio_url":"data:audio/mpeg;base64,SUQz"}
        """
        let decodedStr = try JSONDecoder().decode(MessageContentPart.self, from: Data(jsonString.utf8))
        if case .audioInput(let data, let format) = decodedStr {
            #expect(data == "SUQz")
            #expect(format == "mp3")
        } else {
            Issue.record("Expected .audioInput for string audio_url, got \(decodedStr)")
        }
    }
}
