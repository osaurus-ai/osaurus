//
//  UnlimitedSVGOsaurusSupportTests.swift
//  OsaurusCoreTests
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Unlimited-SVG (MXFP8 & JANG_4K) Osaurus Support")
struct UnlimitedSVGOsaurusSupportTests {

    private func makeBundle(
        quantizationJSON: String,
        jangConfigJSON: String,
        modelName: String
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unlimited-svg-osaurus-\(modelName)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let config = """
        {
          "model_type": "deepseekocr",
          "architectures": ["DeepseekOCRForCausalLM"],
          "vision_config": {
            "model_type": "vision",
            "image_size": 1024,
            "width": {
              "clip-l-14-224": { "heads": 16, "image_size": 224, "layers": 24, "patch_size": 14, "width": 1024 },
              "sam_vit_b": { "heads": 12, "layers": 12, "width": 768 }
            }
          },
          "language_config": {
            "model_type": "deepseek_v2",
            "hidden_size": 1280,
            "num_hidden_layers": 12,
            "vocab_size": 129280
          },
          "quantization": \(quantizationJSON)
        }
        """
        let processor = """
        {
          "processor_class": "DeepseekVLV2Processor",
          "image_token": "<image>",
          "patch_size": 16,
          "downsample_ratio": 4
        }
        """
        let index = """
        {
          "weight_map": {
            "vision_model.embeddings.patch_embedding.weight": "model-00001-of-00001.safetensors",
            "vision_model.transformer.layers.0.self_attn.qkv_proj.weight": "model-00001-of-00001.safetensors",
            "sam_model.patch_embed.proj.weight": "model-00001-of-00001.safetensors",
            "projector.layers.weight": "model-00001-of-00001.safetensors"
          }
        }
        """
        let header: [String: Any] = [
            "vision_model.embeddings.patch_embedding.weight": ["dtype": "F16", "shape": [2], "data_offsets": [0, 4]],
            "vision_model.transformer.layers.0.self_attn.qkv_proj.weight": ["dtype": "F16", "shape": [2], "data_offsets": [4, 8]],
            "sam_model.patch_embed.proj.weight": ["dtype": "F16", "shape": [2], "data_offsets": [8, 12]],
            "projector.layers.weight": ["dtype": "U32", "shape": [2], "data_offsets": [12, 20]],
        ]
        let headerData = try JSONSerialization.data(withJSONObject: header)
        var length = UInt64(headerData.count).littleEndian
        var safetensors = withUnsafeBytes(of: &length) { Data($0) }
        safetensors.append(headerData)
        safetensors.append(Data(count: 20))

        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(jangConfigJSON.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
        try Data(processor.utf8).write(to: dir.appendingPathComponent("processor_config.json"))
        try Data(index.utf8).write(to: dir.appendingPathComponent("model.safetensors.index.json"))
        try Data(#"{}"#.utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        try safetensors.write(to: dir.appendingPathComponent("model-00001-of-00001.safetensors"))
        return dir
    }

    @Test("Unlimited-SVG-MXFP8 and Unlimited-SVG-JANG_4K are detected as image-only VLMs without tool calling or DeepSeek DSML guidance")
    func unlimitedSVGBundlesDetectedCleanly() throws {
        let mxfp8Dir = try makeBundle(
            quantizationJSON: """
            {"group_size": 32, "bits": 8, "mode": "mxfp8", "quantization_backend": "mx.quantize", "vision": "fp16_passthrough", "calibration": "calibrated_mxfp8"}
            """,
            jangConfigJSON: """
            {"version": 2, "weight_format": "mxfp8", "profile": "MXFP8", "has_vision": true}
            """,
            modelName: "mxfp8")
        defer { try? FileManager.default.removeItem(at: mxfp8Dir) }

        let jang4kDir = try makeBundle(
            quantizationJSON: """
            {"group_size": 64, "bits": 4, "mode": "affine", "language_model.lm_head": {"bits": 8, "group_size": 64, "mode": "affine"}}
            """,
            jangConfigJSON: """
            {"version": 2, "profile": "JANG_4K", "architecture": {"type": "deepseekocr", "has_vision": true, "has_moe": true}}
            """,
            modelName: "jang4k")
        defer { try? FileManager.default.removeItem(at: jang4kDir) }

        for (dir, id) in [
            (mxfp8Dir, "OsaurusAI/Unlimited-SVG-MXFP8"),
            (jang4kDir, "OsaurusAI/Unlimited-SVG-JANG_4K"),
        ] {
            #expect(ModelFormatDetection.isMLXFormat(at: dir, refresh: true))
            #expect(VLMDetection.isVLM(modelType: "deepseekocr"))
            #expect(VLMDetection.isVLM(at: dir))

            let caps = ModelMediaCapabilities.from(directory: dir, modelId: id)
            #expect(caps == .imageOnly)
            #expect(caps.supportsImage)
            #expect(!caps.supportsVideo)
            #expect(!caps.supportsAudio)

            // Tool-less VLM: both by repo ID and by config.json model_type (even with arbitrary name).
            #expect(!MLXService.supportsLocalToolCalling(modelName: id, modelId: id, modelDirectory: dir))
            #expect(!MLXService.supportsLocalToolCalling(
                modelName: "custom-local-svg", modelId: "custom/local-svg", modelDirectory: dir))

            // Must not receive DeepSeek-V4 DSML tool-calling guidance.
            #expect(ModelFamilyGuidance.family(for: id, modelType: "deepseekocr") == .other)
        }
    }
}
