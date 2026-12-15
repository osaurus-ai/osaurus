//
//  Qwen4MoeOsaurusSupportTests.swift
//  OsaurusCoreTests
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct Qwen4MoeOsaurusSupportTests {

    @Test func localScanCountsBothJangAndRawQwen4PLETablesAsSSDResident() throws {
        for (label, tensorName) in [
            ("jang", "language_model.layers.1.ple.ngram_embedding.shards.0.weight"),
            ("raw-hf", "model.language_model.layers.1.ple.ple_embedding.ngram_embedding.weight"),
        ] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ssd-qwen4-\(label)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            try Data(#"{"model_type":"qwen4_moe"}"#.utf8)
                .write(to: dir.appendingPathComponent("config.json"))
            let pleBytes = 16_384
            let trunkBytes = 4_096
            let header: [String: Any] = [
                tensorName: [
                    "dtype": "U32",
                    "shape": [pleBytes / 4],
                    "data_offsets": [0, pleBytes],
                ],
                "language_model.layers.0.mlp.gate.weight": [
                    "dtype": "BF16",
                    "shape": [trunkBytes / 2],
                    "data_offsets": [pleBytes, pleBytes + trunkBytes],
                ],
            ]
            let headerData = try JSONSerialization.data(withJSONObject: header)
            var length = UInt64(headerData.count).littleEndian
            var file = withUnsafeBytes(of: &length) { Data($0) }
            file.append(headerData)
            file.append(Data(count: pleBytes + trunkBytes))
            try file.write(to: dir.appendingPathComponent("model-00001-of-00001.safetensors"))

            #expect(ModelSSDResidency.localSSDResidentBytes(at: dir) == Int64(pleBytes))
            #expect(
                ModelRuntime.residentWeightBytes(
                    rawWeightsBytes: Int64(pleBytes + trunkBytes), modelDirectory: dir)
                    == Int64(trunkBytes))
        }
    }

    @Test func mlxModelResidentWeightEstimateSubtractsQwen4PLETable() {
        let gib: Int64 = 1_073_741_824
        let model = MLXModel(
            id: "OsaurusAI/Qwen4-35B-A3B-JANGHT3.0",
            name: "Qwen4-35B-A3B-JANGHT3.0",
            description: "Qwen4 35B A3B JANGHT3.0",
            downloadURL: "https://huggingface.co/OsaurusAI/Qwen4-35B-A3B-JANGHT3.0",
            downloadSizeBytes: 25 * gib + 700_000_000,
            weightSizeBytes: Int64(24.64 * Double(gib)),
            ssdResidentBytes: Int64(11.92 * Double(gib))
        )
        let resident = model.residentWeightEstimateBytes
        #expect(resident != nil)
        #expect(abs(resident! - Int64(12.72 * Double(gib))) < 20_000_000)
    }

    @Test func declaredReasoningEffortParsesQwen4OffEffortWithoutEnableThinkingCollision() throws {
        let jangConfig = """
        {
          "architecture": "qwen4_moe",
          "reasoning": {
            "supported": true,
            "default": "on",
            "supported_reasoning_efforts": ["low", "high", "xhigh"],
            "default_reasoning_effort": "high",
            "supports_disabling": true,
            "off_effort": "off",
            "reasoning_effort_transport": "chat_template_kwarg",
            "reasoning_effort_template_key": "reasoning_effort",
            "preserve_thinking_supported": true,
            "preserve_thinking_default": true,
            "preserve_thinking_transport": "chat_template_kwarg"
          }
        }
        """
        let declaration = try #require(
            DeclaredReasoningEffort.parseJangDeclaration(data: Data(jangConfig.utf8)))
        #expect(declaration.preserveThinking?.defaultOn == true)
        guard case .modeKwargs(let levels, let defaultLevel, let kwargs) = declaration.control else {
            Issue.record("Expected .modeKwargs control for Qwen4 off_effort declaration")
            return
        }
        #expect(levels == ["low", "high", "xhigh"])
        #expect(defaultLevel == "high")
        #expect(kwargs["none"] == ["reasoning_effort": .string("off")])
        #expect(kwargs["low"] == ["reasoning_effort": .string("low")])
        #expect(kwargs["high"] == ["reasoning_effort": .string("high")])
        #expect(kwargs["xhigh"] == ["reasoning_effort": .string("xhigh")])
    }

    @Test func localGenerationDefaultsParsesQwen4SamplingModesThinkingAndInstruct() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gen-defaults-qwen4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let jangConfig = """
        {
          "architecture": "qwen4_moe",
          "chat": {
            "sampling_defaults": {
              "temperature": 1.0,
              "top_p": 0.95,
              "top_k": 20,
              "min_p": 0.0,
              "presence_penalty": 0.0,
              "repetition_penalty": 1.0
            },
            "sampling_modes": {
              "thinking": {
                "temperature": 1.0,
                "top_p": 0.95,
                "top_k": 20,
                "min_p": 0.0,
                "presence_penalty": 0.0,
                "repetition_penalty": 1.0
              },
              "instruct": {
                "temperature": 0.7,
                "top_p": 0.8,
                "top_k": 20,
                "min_p": 0.0,
                "presence_penalty": 1.5,
                "repetition_penalty": 1.0
              }
            },
            "default_sampling_mode": "thinking"
          },
          "reasoning": {
            "supported": true,
            "default": "on"
          }
        }
        """
        try Data(jangConfig.utf8).write(to: dir.appendingPathComponent("jang_config.json"))

        let defaults = LocalGenerationDefaults.load(fromDirectory: dir)
        #expect(defaults.defaultThinkingEnabled == true)
        #expect(defaults.temperature == 1.0)
        #expect(defaults.topP == 0.95)
        #expect(defaults.topK == 20)

        let thinking = defaults.resolvingThinking(true)
        #expect(thinking.temperature == 1.0)
        #expect(thinking.topP == 0.95)
        #expect(thinking.presencePenalty == 0.0)

        let instruct = defaults.resolvingThinking(false)
        #expect(instruct.temperature == 0.7)
        #expect(instruct.topP == 0.8)
        #expect(instruct.presencePenalty == 1.5)
    }

    @Test func qwen4MoeIsRecognizedAsVideoCapableWhenVisionTowerPresent() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-qwen4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let config = """
        {
          "model_type": "qwen4_moe",
          "vision_config": { "model_type": "qwen4_moe_vision", "depth": 1 }
        }
        """
        let index = """
        {
          "weight_map": {
            "visual.patch_embed.proj.weight": "model-00001-of-00001.safetensors",
            "visual.blocks.0.attn.qkv.weight": "model-00001-of-00001.safetensors",
            "visual.merger.linear_fc1.weight": "model-00001-of-00001.safetensors"
          }
        }
        """
        let header: [String: Any] = [
            "visual.patch_embed.proj.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [0, 4]],
            "visual.blocks.0.attn.qkv.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [4, 8]],
            "visual.merger.linear_fc1.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [8, 12]],
        ]
        let headerData = try JSONSerialization.data(withJSONObject: header)
        var length = UInt64(headerData.count).littleEndian
        var safetensors = withUnsafeBytes(of: &length) { Data($0) }
        safetensors.append(headerData)
        safetensors.append(Data(count: 12))
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(index.utf8).write(to: dir.appendingPathComponent("model.safetensors.index.json"))
        try Data(#"{"processor_class":"Qwen4VLProcessor"}"#.utf8)
            .write(to: dir.appendingPathComponent("preprocessor_config.json"))
        try Data(#"{}"#.utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        try safetensors.write(to: dir.appendingPathComponent("model-00001-of-00001.safetensors"))

        let caps = ModelMediaCapabilities.from(directory: dir, modelId: "OsaurusAI/Qwen4-35B-A3B-JANGHT3.0")
        #expect(caps.supportsImage)
        #expect(caps.supportsVideo)
        #expect(!caps.supportsAudio)
    }

    @Test func chungulusQwen4ExpVisionTowerAndPLEEmbeddingAreDetected() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-qwen4-chungulus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let config = """
        {
          "model_type": "qwen4_exp",
          "vision_config": { "model_type": "qwen3_vl", "depth": 1 }
        }
        """
        let pleWeightKey = "language_model.model.layers.1.ple.ple_embedding.ngram_embedding.shards.0.weight"
        let index = """
        {
          "weight_map": {
            "vision_tower.patch_embed.proj.weight": "model-00001-of-00001.safetensors",
            "vision_tower.blocks.0.attn.qkv.weight": "model-00001-of-00001.safetensors",
            "vision_tower.merger.linear_fc1.weight": "model-00001-of-00001.safetensors",
            "\(pleWeightKey)": "model-00001-of-00001.safetensors"
          }
        }
        """
        let header: [String: Any] = [
            "vision_tower.patch_embed.proj.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [0, 4]],
            "vision_tower.blocks.0.attn.qkv.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [4, 8]],
            "vision_tower.merger.linear_fc1.weight": ["dtype": "BF16", "shape": [2], "data_offsets": [8, 12]],
            pleWeightKey: ["dtype": "U32", "shape": [4, 2], "data_offsets": [12, 44]],
        ]
        let headerData = try JSONSerialization.data(withJSONObject: header)
        var length = UInt64(headerData.count).littleEndian
        var safetensors = withUnsafeBytes(of: &length) { Data($0) }
        safetensors.append(headerData)
        safetensors.append(Data(count: 44))
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(index.utf8).write(to: dir.appendingPathComponent("model.safetensors.index.json"))
        try Data(#"{"processor_class":"Qwen4VLProcessor"}"#.utf8)
            .write(to: dir.appendingPathComponent("preprocessor_config.json"))
        try Data(#"{}"#.utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        try safetensors.write(to: dir.appendingPathComponent("model-00001-of-00001.safetensors"))

        let caps = ModelMediaCapabilities.from(
            directory: dir,
            modelId: "Chungulus/Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP")
        #expect(caps.supportsImage)
        #expect(caps.supportsVideo)
        #expect(!caps.supportsAudio)
        #expect(ModelSSDResidency.isSSDResidentTensor(pleWeightKey))
        #expect(ModelSSDResidency.localNGramBytes(at: dir) == 32)
    }

    @MainActor
    @Test func qwen4AgentGenerationSettingsEditorRendersCleanly() async throws {
        // Hermetic local Qwen4-35B-A3B fixture bundle so the editor resolves real bundle-driven
        // generation defaults (temp=1.0, top_p=0.95, top_k=20), Qwen4 reasoning efforts, and
        // bundled DFlash2 speculative decoding without touching external volumes.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen4-ui-fixture-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("OsaurusAI/Qwen4-35B-A3B-JANGHT3.0")
        let dflashDir = bundle.appendingPathComponent("dflash2")
        try FileManager.default.createDirectory(at: dflashDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(#"{"model_type":"qwen4_moe","text_config":{"model_type":"qwen4_moe_text","hidden_size":2048,"num_hidden_layers":40,"vocab_size":248320}}"#.utf8)
            .write(to: bundle.appendingPathComponent("config.json"))
        try Data(#"{"temperature":1.0,"top_p":0.95,"top_k":20,"min_p":0.0,"presence_penalty":0.0,"repetition_penalty":1.0}"#.utf8)
            .write(to: bundle.appendingPathComponent("generation_config.json"))
        try Data(#"{"architecture":"qwen4_moe","chat":{"sampling_defaults":{"temperature":1.0,"top_p":0.95,"top_k":20,"min_p":0.0,"presence_penalty":0.0,"repetition_penalty":1.0},"default_sampling_mode":"thinking"},"reasoning":{"supported":true,"default":"on","supported_reasoning_efforts":["low","high","xhigh"],"default_reasoning_effort":"high","supports_disabling":true,"off_effort":"off","reasoning_effort_transport":"chat_template_kwarg"}}"#.utf8)
            .write(to: bundle.appendingPathComponent("jang_config.json"))
        try Data(#"{"model_type":"dflash","block_size":8,"hidden_size":2048,"num_hidden_layers":5,"vocab_size":248320,"target_layer_ids":[1,9,17,25,33],"dflash_config":{"block_size":8,"target_layer_ids":[1,9,17,25,33],"num_target_layers":null}}"#.utf8)
            .write(to: dflashDir.appendingPathComponent("config.json"))
        try Data(#"{}"#.utf8).write(to: bundle.appendingPathComponent("tokenizer.json"))
        let tinyHeader = Data(#"{"w":{"dtype":"BF16","shape":[1],"data_offsets":[0,2]}}"#.utf8)
        var tinyLen = UInt64(tinyHeader.count).littleEndian
        var tinyST = withUnsafeBytes(of: &tinyLen) { Data($0) }
        tinyST.append(tinyHeader)
        tinyST.append(Data(count: 2))
        try tinyST.write(to: bundle.appendingPathComponent("model.safetensors"))
        try tinyST.write(to: dflashDir.appendingPathComponent("model.safetensors"))

        let previousOverride = ExternalModelLocator.testRootsOverride
        ExternalModelLocator.testRootsOverride = [(root, .customModelFolder)]
        ExternalModelLocator.rescan()
        LocalGenerationDefaults.invalidate()
        DeclaredReasoningEffort.invalidate()
        defer {
            ExternalModelLocator.testRootsOverride = previousOverride
            LocalGenerationDefaults.invalidate()
            DeclaredReasoningEffort.invalidate()
        }

        let theme = CustomizableTheme.dark()
        let editorView = ScrollView {
            AgentGenerationSettingsEditor(
                modelID: "qwen4-35b-a3b-janght3.0",
                modelIsLocal: true,
                catalogCapabilities: ModelReasoningCapabilities(
                    levels: ["none", "low", "high", "xhigh"].map { ModelReasoningCapabilities.Level(id: $0) },
                    defaultLevelId: "high"
                ),
                savedTemperature: nil,
                savedMaxTokens: nil,
                savedSettings: AgentGenerationSettings(
                    reasoningEffort: "high",
                    speculativeDecoding: true,
                    keepCacheInRAM: true
                ),
                onSave: { _ in }
            )
            .padding(24)
        }
        .frame(width: 760, height: 1180)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
        .tint(theme.action.primary.default.background)

        let host = NSHostingView(rootView: editorView)
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 1180)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        var savedRep: NSBitmapImageRep?
        for attempt in 1...4 {
            try await Task.sleep(nanoseconds: UInt64(attempt) * 250_000_000)
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                savedRep = rep
            }
        }
        let rep = try #require(savedRep)
        #expect(rep.pixelsWide > 100 && rep.pixelsHigh > 100)
        if let snapDir = ProcessInfo.processInfo.environment["OSAURUS_QWEN4_SNAPSHOT_DIR"], !snapDir.isEmpty {
            let url = URL(fileURLWithPath: snapDir).appendingPathComponent("qwen4_ui_agent_generation_settings.png")
            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: url)
            }
        }
    }
}
