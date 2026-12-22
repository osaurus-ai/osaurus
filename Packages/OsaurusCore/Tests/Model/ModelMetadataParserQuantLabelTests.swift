//
//  ModelMetadataParserQuantLabelTests.swift
//  osaurusTests
//
//  Covers the quantization-label parsing for the JANG mixed-precision
//  suffixes (`JANG_4M/4K/2L/2S`). These rows previously rendered "—" in the
//  Quant column; surfacing the bit-class label keeps precision visible.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ModelMetadataParserQuantLabelTests {

    @Test func parsesJANGMixedPrecisionLabels() {
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Qwen3.5-122B-A10B-JANG_4K") == "JANG 4K"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Gemma-4-26B-A4B-it-JANG_2L") == "JANG 2L"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Gemma-4-31B-it-JANG_4M") == "JANG 4M"
        )
    }

    /// TurboQuant (`JANGTQ*`) keeps its own label and must not be swallowed by
    /// the new bare-`JANG_` branch.
    @Test func turboQuantLabelsUnchanged() {
        #expect(ModelMetadataParser.quantization(from: "OsaurusAI/Ling-2.6-flash-JANGTQ") == "JANGTQ")
        #expect(ModelMetadataParser.quantization(from: "OsaurusAI/MiniMax-M2.7-JANGTQ4") == "JANGTQ4")
    }

    /// MXFP / explicit bit-width labels are still parsed as before.
    @Test func precisionFormatsUnchanged() {
        #expect(ModelMetadataParser.quantization(from: "OsaurusAI/gemma-4-12B-it-MXFP8") == "MXFP8")
        #expect(ModelMetadataParser.quantization(from: "OsaurusAI/gemma-4-12B-it-qat-MXFP4") == "MXFP4")
        #expect(ModelMetadataParser.quantization(from: "OsaurusAI/gemma-4-E4B-it-8bit") == "8-bit")
    }

    @Test func parsesBonsaiLowBitLabels() {
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Bonsai-27b-Ternary-JANG")
                == "Ternary"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Bonsai-27b-1bit-JANG")
                == "1-bit"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Bonsai-2.5-27B-1.75bit-JANG")
                == "1.75-bit"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Bonsai-2.5-27B-1.75-bit-JANG")
                == "1.75-bit"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Bonsai-2.5-27B-1.75b-JANG")
                == "1.75-bit"
        )
        #expect(
            ModelMetadataParser.quantizationOllama(from: "OsaurusAI/Bonsai-2.5-27B-1.75bit-JANG")
                == "1.75-bit"
        )
        // Standard parameter counts like `1.7B` must never be misread as bit widths.
        #expect(ModelMetadataParser.quantization(from: "Qwen/Qwen3-1.7B") == nil)
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Bonsai-2.5-27B-1.75bit-JANG")
                == "osaurusai/bonsai-2.5-27b"
        )
    }

    @Test func parsesGGUFAndOllamaQuantizationLabels() {
        let cases: [(String, String)] = [
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-F16.gguf", "F16"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-F32.gguf", "F32"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-BF16.gguf", "BF16"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q2_K.gguf", "Q2_K"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q3_K_M.gguf", "Q3_K_M"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q4_0.gguf", "Q4_0"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q4_0_4_4.gguf", "Q4_0_4_4"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q4_K_M.gguf", "Q4_K_M"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q5_K_S.gguf", "Q5_K_S"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q6_K.gguf", "Q6_K"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-Q8_0.gguf", "Q8_0"),
            ("unsloth/Bonsai-8B-GGUF/Bonsai-8B-Q1_0_G128.gguf", "Q1_0_G128"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-IQ1_S.gguf", "IQ1_S"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-IQ2_XXS.gguf", "IQ2_XXS"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-IQ3_M.gguf", "IQ3_M"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-IQ4_XS.gguf", "IQ4_XS"),
            ("unsloth/Qwen3-8B-GGUF/Qwen3-8B-IQ4_NL.gguf", "IQ4_NL"),
            ("OsaurusAI/gemma-4-12B-it-MXFP4", "MXFP4"),
            ("nvidia/Llama-3.3-70B-NVFP4", "NVFP4"),
            ("turboderp/Llama-3.3-70B-Instruct-4.0bpw-exl3", "EXL3 4.0bpw"),
        ]
        for (repoId, expected) in cases {
            #expect(ModelMetadataParser.quantization(from: repoId) == expected, "\(repoId)")
            #expect(ModelMetadataParser.quantizationOllama(from: repoId) == expected, "\(repoId)")
        }
    }

    @Test func modelInfoShowResponseDetectsGGUFAndEXL3Formats() {
        let gguf = ModelInfo(
            name: "unsloth/Qwen3-8B-Q4_K_M.gguf",
            model: .init(
                architecture: "qwen3",
                parameters: "8B",
                contextLength: 32768,
                embeddingLength: nil,
                quantization: "Q4_K_M"
            ),
            capabilities: ["completion", "tools"],
            parameters: .init(temperature: nil, topP: nil, topK: nil, stop: nil, repeatPenalty: nil)
        )
        #expect(gguf.toShowResponse().details.format == "gguf")

        let exl3 = ModelInfo(
            name: "turboderp/Llama-3.3-70B-Instruct-4.0bpw-exl3",
            model: .init(
                architecture: "llama",
                parameters: "70B",
                contextLength: 131072,
                embeddingLength: 8192,
                quantization: "EXL3 4.0bpw"
            ),
            capabilities: ["completion"],
            parameters: .init(temperature: nil, topP: nil, topK: nil, stop: nil, repeatPenalty: nil)
        )
        #expect(exl3.toShowResponse().details.format == "exl3")

        let safetensors = ModelInfo(
            name: "mlx-community/Qwen3-8B-4bit",
            model: .init(
                architecture: "qwen3",
                parameters: "8B",
                contextLength: 32768,
                embeddingLength: 4096,
                quantization: "Q4_0"
            ),
            capabilities: ["completion"],
            parameters: .init(temperature: nil, topP: nil, topK: nil, stop: nil, repeatPenalty: nil)
        )
        #expect(safetensors.toShowResponse().details.format == "safetensors")
    }

    @Test func parsesBareAndVersionedJANGHTLabels() {
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Raptor-1.0-Preview-JANGHT")
                == "JANGHT"
        )
        #expect(
            ModelMetadataParser.quantization(from: "OsaurusAI/Qwen4-35B-A3B-JANGHT2.3")
                == "JANGHT2.3"
        )
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-1.0-Preview-JANGHT")
                == "osaurusai/raptor-1.0-preview"
        )
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-1.0-Preview-JANGHT")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-1.0-Preview-JANGHT2.1")
        )
        #expect(
            !ModelMetadataParser.simpleName(from: "Raptor-1.0-Preview-JANGHT")
                .localizedCaseInsensitiveContains("janght")
        )
    }

    @Test func parsesEXL3RepoNamingPatternsAndExactBPWSizing() throws {
        // Common Hugging Face EXL3 naming conventions.
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Llama-3.3-70B-Instruct-4.0bpw-exl3")
                == "EXL3 4.0bpw"
        )
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Qwen3-32B-4.25bpw-h6-exl3")
                == "EXL3 4.25bpw"
        )
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Qwen3-32B-4.0bpw-h6")
                == "EXL3 4.0bpw"
        )
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Qwen3-32B-exl3-4.0bpw")
                == "EXL3 4.0bpw"
        )
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Qwen3-32B-EXL3_3.5bpw")
                == "EXL3 3.5bpw"
        )
        #expect(
            ModelMetadataParser.quantization(from: "turboderp/Qwen3-32B-EXL3")
                == "EXL3"
        )

        // Exact bpw feeds MLXModel.totalSizeEstimateBytes accurately.
        let model425 = MLXModel(
            id: "turboderp/Qwen3-32B-4.25bpw-h6-exl3",
            name: "Qwen3 32B",
            description: "",
            downloadURL: "https://example.invalid/qwen3-4.25bpw"
        )
        // 32B * (4.25 / 8.0) bytes/param = 17_000_000_000 bytes
        #expect(model425.totalSizeEstimateBytes == 17_000_000_000)

        let model40 = MLXModel(
            id: "turboderp/Qwen3-32B-4.0bpw-h6",
            name: "Qwen3 32B",
            description: "",
            downloadURL: "https://example.invalid/qwen3-4.0bpw"
        )
        // 32B * (4.0 / 8.0) bytes/param = 16_000_000_000 bytes
        #expect(model40.totalSizeEstimateBytes == 16_000_000_000)
    }

    @Test func mlxModelQuantizationFallsBackToConfigJsonAndTrexInspectorForEXL3() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-exl3-quant-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Complete minimal bundle so `isDownloaded` is true, with NO `exl3` in the id/folder name.
        let configJSON: [String: Any] = [
            "model_type": "llama",
            "quantization_config": [
                "quant_method": "exl3",
                "bits": 4.25,
                "head_bits": 6,
            ],
        ]
        let configData = try JSONSerialization.data(withJSONObject: configJSON)
        try configData.write(to: dir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        try Data(repeating: 0, count: 16).write(to: dir.appendingPathComponent("model.safetensors"))

        MLXModelDownloadCache.invalidateAll()
        let model = MLXModel(
            id: "custom/Llama-3.3-8B-Instruct",
            name: "Llama 3.3 8B",
            description: "",
            downloadURL: "https://example.invalid/custom-exl3",
            bundleDirectory: dir
        )
        #expect(model.isDownloaded == true)
        #expect(model.quantization == "EXL3 4.25bpw")
        // 8B * (4.25 / 8.0) = 4_250_000_000 bytes
        #expect(model.totalSizeEstimateBytes == 4_250_000_000)

        // When `config.json` has no `quantization_config`, `MLXModel.quantization` falls back
        // to `TrexBundleInspector` to detect `.exl3` from bundle headers/tensors.
        let inspectorDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-exl3-inspector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inspectorDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inspectorDir) }
        try JSONSerialization.data(withJSONObject: ["model_type": "llama"])
            .write(to: inspectorDir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: inspectorDir.appendingPathComponent("tokenizer.json"))
        try Data(repeating: 0, count: 16).write(to: inspectorDir.appendingPathComponent("model.safetensors"))

        if LocalRuntimeBackends.isTrexLinked {
            let prevInspector = LocalRuntimeBackends.trexBundleInspector
            defer {
                LocalRuntimeBackends.registerTrexBundleInspector(prevInspector)
                NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            }
            struct StubEXL3Inspector: LocalBundleInspector {
                let engine: LocalInferenceEngine = .trex
                let target: URL
                func inspect(directory: URL) throws -> LocalBundleInspection {
                    LocalBundleInspection(
                        directory: directory,
                        modelType: "llama",
                        format: directory.standardizedFileURL == target.standardizedFileURL ? .exl3 : .unknown,
                        supportedEngines: [.trex]
                    )
                }
                func canLoad(directory: URL) -> Bool {
                    directory.standardizedFileURL == target.standardizedFileURL
                }
            }
            LocalRuntimeBackends.registerTrexBundleInspector(StubEXL3Inspector(target: inspectorDir))
            NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            MLXModelDownloadCache.invalidateAll()
            let inspectorModel = MLXModel(
                id: "custom/Trellis-8B",
                name: "Trellis 8B",
                description: "",
                downloadURL: "https://example.invalid/trellis",
                bundleDirectory: inspectorDir
            )
            #expect(inspectorModel.isDownloaded == true)
            #expect(inspectorModel.quantization == "EXL3")
        }
    }
}
