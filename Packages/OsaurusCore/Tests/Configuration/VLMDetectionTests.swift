//
//  VLMDetectionTests.swift
//  osaurus
//
//  Locks the model-type and vision_config detection that decides whether
//  a request routes through the VLM factory or the LLM factory in vmlx.
//
//  The VLM factory in vmlx-swift-lm registers `zaya1_vl` (real native
//  runtime as of vmlx 7e29418); ZAYA1-VL bundles silently mis-route to
//  the LLM path and fail at first inference if `VLMTypeRegistry.
//  supportedModelTypes` ever drops the entry. These tests catch that
//  regression at the osaurus layer without needing a loaded MLX model.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite struct VLMDetectionTests {

    // MARK: - model_type registry

    /// ZAYA1-VL was added to the VLM factory in vmlx commit `7e29418`;
    /// this test pins that osaurus's `VLMDetection` sees it as VLM via
    /// the `VLMTypeRegistry.supportedModelTypes` delegation. If this
    /// fails, the picker will route ZAYA1-VL bundles through the LLM
    /// path and the user will hit a vmlx unsupported-model throw.
    @Test func isVLMModelType_recognizesZaya1VL() {
        #expect(VLMDetection.isVLM(modelType: "zaya1_vl"))
    }

    /// Text ZAYA (`model_type=zaya`) is an LLM, not a VLM. Even though
    /// the family is related, ZAYA1-VL bundles use `model_type=zaya1_vl`
    /// and bare `zaya` must route through the LLM factory.
    @Test func isVLMModelType_rejectsTextZaya() {
        #expect(
            !VLMDetection.isVLM(modelType: "zaya"),
            "Text ZAYA (`model_type=zaya`) must not route through the VLM factory."
        )
    }

    @Test func isVLMModelType_recognizesQwen2_5VL() {
        #expect(VLMDetection.isVLM(modelType: "qwen2_5_vl"))
    }

    @Test func isVLMModelType_recognizesDiffusionGemma() {
        #expect(VLMDetection.isVLM(modelType: "diffusion_gemma"))
        #expect(!VLMDetection.isVLM(modelType: "diffusion_gemma_text"))
    }

    @Test func isVLMModelType_preservesCaseSensitiveRegistryEntries() {
        #expect(VLMDetection.isVLM(modelType: "NemotronH_Nano_Omni_Reasoning_V3"))
    }

    @Test func isVLMDeepseekV41_modelTypeAndInstalledBundle() throws {
        #expect(LocalVisionEvidence.deepseekV41VisionRuntimeAvailable)
        #expect(VLMDetection.isVLM(modelType: "deepseek_v41"))
        #expect(!VLMDetection.isVLM(modelType: "deepseek_v4"))
        let root = try VisionBundleFixture.makeDeepseekV41()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(VLMDetection.isVLM(at: root))
    }

    @Test func isVLMInkling2_modelTypeAndInstalledBundles() throws {
        #expect(LocalVisionEvidence.inkling2VisionRuntimeAvailable)
        #expect(VLMDetection.isVLM(modelType: "inkling2_loop"))
        for layout in ["official", "mlxlm"] {
            let root = try VisionBundleFixture.makeInkling2(layout: layout)
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(VLMDetection.isVLM(at: root), "layout \(layout)")
        }
        // A tower missing a block or the projector is not image-capable.
        for omit in ["layers.1.self_attn", "proj_out", "patch_embedding"] {
            let root = try VisionBundleFixture.makeInkling2(omit: omit)
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(!VLMDetection.isVLM(at: root), "omitting \(omit)")
        }
    }

    @Test func isVLMModelType_rejectsUnknownArchitecture() {
        #expect(!VLMDetection.isVLM(modelType: "totally_made_up_arch_xyz"))
    }

    @Test func isVLMModelType_rejectsEmptyString() {
        #expect(!VLMDetection.isVLM(modelType: ""))
    }

    // MARK: - directory-based detection (vision_config disambiguator)

    /// Bundles with both LLM and VLM `model_type` registrations (e.g.
    /// `gemma4`) are disambiguated by `vision_config` presence in
    /// `config.json`. This test pins the truthy path.
    @Test func isVLMAtDirectory_trueWhenVisionConfigPresent() throws {
        let tmp = try VisionBundleFixture.make(type: "qwen2_5_vl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(VLMDetection.isVLM(at: tmp))
    }

    @Test func isVLMAtDirectory_falseWhenVisionConfigAbsent() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeConfig(
            at: tmp,
            json: #"{"model_type": "zaya"}"#
        )
        #expect(!VLMDetection.isVLM(at: tmp))
    }

    /// Nemotron Omni's outer multimodal contract lives in config_omni.json;
    /// config.json intentionally remains the inner text decoder config. The
    /// picker detector must make the same sidecar decision as vMLX's
    /// VLMModelFactory or an installed Omni bundle is displayed/routed as a
    /// text model even though the runtime loads NemotronHOmni.
    @Test func isVLMAtDirectory_sidecarAloneCannotProveVision() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeConfig(
            at: tmp,
            json: #"{"model_type": "nemotron_h", "_jang_modality": "text"}"#
        )
        try #"{"model_type": "NemotronH_Nano_Omni_Reasoning_V3"}"#
            .write(
                to: tmp.appendingPathComponent("config_omni.json"),
                atomically: true,
                encoding: .utf8
            )

        #expect(!VLMDetection.isVLM(at: tmp))
    }

    @Test func isVLMAtDirectory_falseWhenConfigMissing() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        // Directory does not exist; isVLM must not crash and must
        // return false.
        #expect(!VLMDetection.isVLM(at: tmp))
    }

    @Test func isVLMAtDirectory_bailingMoeV3VLRequiresCompleteVisionWeights() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeConfig(
            at: tmp,
            json: """
            {
              "model_type": "bailing_moe_v3_vl",
              "vision_config": {"depth": 2},
              "quantization_config": {"quant_method": "compressed-tensors", "format": "mixed-precision"}
            }
            """
        )
        try Data(#"{"processor_class": "BailingMM2Processor", "image_processor_type": "BailingMM2ImageProcessor"}"#.utf8)
            .write(to: tmp.appendingPathComponent("preprocessor_config.json"))

        func writeShard(tensors: [String]) throws {
            var header: [String: Any] = ["__metadata__": ["format": "pt"]]
            for (idx, name) in tensors.enumerated() {
                header[name] = ["dtype": "F32", "shape": [1], "data_offsets": [idx * 4, (idx + 1) * 4]]
            }
            let json = try JSONSerialization.data(withJSONObject: header)
            var length = UInt64(json.count).littleEndian
            var data = withUnsafeBytes(of: &length) { Data($0) }
            data.append(json)
            data.append(Data(repeating: 0, count: tensors.count * 4))
            try data.write(to: tmp.appendingPathComponent("model.safetensors"))
        }

        // Complete Ling-3.2 vision tower + linear_proj -> VLM detected (even with pt-tagged MXFP4 shard).
        try writeShard(tensors: [
            "model.visual.patch_embed.proj.weight",
            "model.visual.merger.norm.weight",
            "linear_proj.0.weight",
            "linear_proj.2.weight",
            "model.visual.blocks.0.attn.qkv.weight",
            "model.visual.blocks.1.attn.qkv.weight",
        ])
        #expect(VLMDetection.isVLM(modelType: "bailing_moe_v3_vl"))
        #expect(LocalVisionEvidence.inspect(tmp, refresh: true).hasVision)

        // Missing linear_proj.2 -> rejected cleanly.
        try writeShard(tensors: [
            "model.visual.patch_embed.proj.weight",
            "model.visual.merger.norm.weight",
            "linear_proj.0.weight",
            "model.visual.blocks.0.attn.qkv.weight",
            "model.visual.blocks.1.attn.qkv.weight",
        ])
        #expect(!LocalVisionEvidence.inspect(tmp, refresh: true).hasVision)
    }

    @Test func isVLMAtDirectory_falseOnMalformedJSON() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Truncated JSON — the helper must swallow the parse error and
        // treat the bundle as non-VLM rather than crashing the picker.
        try writeConfig(at: tmp, json: #"{"model_type": "qwen2_5_vl""#)
        #expect(!VLMDetection.isVLM(at: tmp))
    }

    // MARK: - readModelType

    @Test func readModelType_returnsValueFromConfig() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeConfig(
            at: tmp,
            json: #"{"model_type": "zaya1_vl", "vision_config": {}}"#
        )
        #expect(VLMDetection.readModelType(at: tmp) == "zaya1_vl")
    }

    @Test func readModelType_nilWhenConfigMissing() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        #expect(VLMDetection.readModelType(at: tmp) == nil)
    }

    @Test func readModelType_nilWhenModelTypeFieldAbsent() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeConfig(at: tmp, json: #"{"hidden_size": 4096}"#)
        #expect(VLMDetection.readModelType(at: tmp) == nil)
    }

    // MARK: - helpers

    private func makeTempDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: tmp,
            withIntermediateDirectories: true
        )
        return tmp
    }

    private func writeConfig(at directory: URL, json: String) throws {
        try json.data(using: .utf8)!.write(
            to: directory.appendingPathComponent("config.json")
        )
    }
}
