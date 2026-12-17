import Foundation
import MLXLMCommon
import Testing
@testable import OsaurusCore

@Suite("Selected bundle native MTP detection without loading")
struct NativeMTPPreloadDetectionTests {
    @Test("affine 27B and affine/JANGH Flash Next are detected before residency")
    func selectedBundleLayouts() throws {
        for (modelType, format) in [("qwen3_5", "affine"), ("qwen4_exp", "affine"), ("qwen4_exp", "jangh")] {
            let directory = try fixture(modelType: modelType, format: format)
            defer { try? FileManager.default.removeItem(at: directory) }
            // This name intentionally has no catalog entry. The selected URL is authoritative.
            let status = try #require(
                ModelRuntime.inspectLoadingModelMTP(name: "selected-local-alias", directory: directory)
            )
            #expect(status.name == "selected-local-alias")
            #expect(status.bundleHasMTP)
            #expect(status.isTargetMTPFamily)
            #expect(!status.isBlocked)
        }
    }

    @Test("MiMo and N2 aliases cannot suppress another architecture's native head")
    func misleadingTextRuntimeAliases() throws {
        let aliases = ["MiMo-V2.5-JANG_4M", "Nex-N2-Pro-JANGH2"]
        for (modelType, format) in [("qwen3_5", "affine"), ("qwen4_exp", "affine"), ("qwen4_exp", "jangh")] {
            let directory = try fixture(modelType: modelType, format: format)
            defer { try? FileManager.default.removeItem(at: directory) }
            let configData = try Data(contentsOf: directory.appendingPathComponent("config.json"))
            let status = try MTPBundleInspector.inspect(modelDirectory: directory, jangConfig: nil)
            for alias in aliases {
                // Exercise the same exception predicate used before launch inspection.
                #expect(ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(alias))
                #expect(!ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(alias, configData: configData))
                let capability = try #require(ModelRuntime.inspectLoadingModelMTP(name: alias, directory: directory))
                #expect(capability.bundleHasMTP)
                #expect(capability.isTargetMTPFamily)
                var settings = VMLXServerRuntimeSettings()
                settings.mtp.mode = .off
                #expect(
                    settings.resolvedMTPDraftStrategy(
                        configData: configData, jangConfig: nil, status: status, bundleDirectory: directory
                    ) == nil
                )
            }
        }
    }

    @Test("MiMo and N2 launch exception requires matching config architecture")
    func textRuntimeExceptionRequiresConfig() throws {
        for alias in ["MiMo-V2.5-JANG_4M", "Nex-N2-Pro-JANGH2"] {
            for type in ["mimo_v2", "mimo_v2_flash"] {
                let config = try JSONSerialization.data(withJSONObject: ["model_type": type])
                #expect(ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(alias, configData: config))
            }
            for config in [nil, Data("{broken".utf8), Data("{}".utf8),
                Data(#"{"model_type":"mimo_v2","text_config":{"model_type":"qwen4_exp"}}"#.utf8)]
            {
                #expect(!ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(alias, configData: config))
            }
        }
        #expect(!ModelFamilyNames.isMiMoOrN2JANGRuntimeFamily(
            "MiMo-V2.5", configData: Data(#"{"model_type":"mimo_v2"}"#.utf8)))
    }

    @Test("head tensors omitted from index remain visible in its referenced shard")
    func incompleteTensorIndex() throws {
        let directory = try fixture(modelType: "qwen4_exp", indexedHead: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let status = try #require(ModelRuntime.inspectLoadingModelMTP(name: "Flash Next", directory: directory))
        #expect(status.bundleHasMTP)
        #expect(status.isTargetMTPFamily)
    }

    @Test("tuning refusal is separate from head availability")
    func blockedTuningDoesNotEraseAvailability() throws {
        let directory = try fixture(modelType: "qwen3_5")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"native_mtp":{"blocked":true,"manual_blocked":true}}"#.utf8)
            .write(to: directory.appendingPathComponent("vmlx_mtp_tuning.json"))
        let status = try #require(ModelRuntime.inspectLoadingModelMTP(name: "27B", directory: directory))
        #expect(status.bundleHasMTP)
        #expect(status.isTargetMTPFamily)
        #expect(status.isBlocked)
    }

    @Test("config claims alone and unrelated architectures do not imply usable native MTP")
    func negativeLayouts() throws {
        let headless = try fixture(modelType: "qwen3_5", includeHead: false)
        defer { try? FileManager.default.removeItem(at: headless) }
        let missing = try #require(ModelRuntime.inspectLoadingModelMTP(name: "Qwen", directory: headless))
        #expect(!missing.bundleHasMTP)
        let unrelated = try fixture(modelType: "llama")
        defer { try? FileManager.default.removeItem(at: unrelated) }
        let unsupported = try #require(ModelRuntime.inspectLoadingModelMTP(name: "qwen4_exp", directory: unrelated))
        #expect(unsupported.bundleHasMTP)
        #expect(!unsupported.isTargetMTPFamily)
    }

    @Test("malformed config fails inspection without loading a model")
    func malformedConfig() throws {
        let directory = try fixture(modelType: "qwen3_5")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{broken".utf8).write(to: directory.appendingPathComponent("config.json"))
        #expect(ModelRuntime.inspectLoadingModelMTP(name: "Qwen", directory: directory) == nil)
    }

    @Test("opt-in installed bundle inspection uses the real engine without loading")
    func installedBundleInventory() throws {
        guard ProcessInfo.processInfo.environment["OSAURUS_MTP_PRELOAD_LOCAL_PROBE"] == "1" else { return }
        struct InventoryRow: Decodable {
            let name: String
            let path: String
            let hasHead: Bool
        }
        let manifest = try #require(ProcessInfo.processInfo.environment["OSAURUS_MTP_PRELOAD_LOCAL_INVENTORY"])
        let rows = try JSONDecoder().decode([InventoryRow].self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
        #expect(!rows.isEmpty)
        for row in rows {
            let directory = URL(fileURLWithPath: row.path, isDirectory: true)
            let status = try #require(ModelRuntime.inspectLoadingModelMTP(name: row.name, directory: directory))
            let hasHead = row.hasHead
            #expect(status.bundleHasMTP == hasHead)
            #expect(status.isTargetMTPFamily)
            print(
                "MTP-PRELOAD-LOCAL path=\(directory.path) head=\(status.bundleHasMTP) blocked=\(status.isBlocked) status=\(status.statusLine) model_loaded=false"
            )
        }
    }

    @Test("bundled drafter enables default control without inventing a native head")
    func bundledDrafterCapabilityBeforeLoad() throws {
        let directory = try fixture(modelType: "qwen3_5", includeHead: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config =
            #"{"model_type":"qwen3_5","text_config":{"model_type":"qwen3_5_text","hidden_size":5120,"vocab_size":248320,"num_hidden_layers":64}}"#
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
        let drafter = directory.appendingPathComponent("dflash2")
        try FileManager.default.createDirectory(at: drafter, withIntermediateDirectories: true)
        try Data(
            #"{"hidden_size":5120,"vocab_size":248320,"num_target_layers":64,"num_hidden_layers":1,"num_attention_heads":40,"num_key_value_heads":8,"head_dim":128,"intermediate_size":64,"dflash_config":{"selector_top_k":16,"selector_rank":256,"conv_kernel_size":2,"conv_group_size":16,"mask_token_id":248070,"target_layer_ids":[5,19,33,47,61]}}"#
                .utf8
        )
        .write(to: drafter.appendingPathComponent("config.json"))
        let before = try #require(ModelRuntime.inspectLoadingModelMTP(name: "27B", directory: directory))
        #expect(!before.speculationAvailable)
        let shapes = try DFlash2ArtifactMetadata.requiredShapes(
            configData: Data(contentsOf: drafter.appendingPathComponent("config.json"))
        )
        var offset = 0
        var header: [String: Any] = [:]
        for (name, shape) in shapes {
            let end = offset + shape.reduce(2, *)
            header[name] = ["dtype": "BF16", "shape": shape, "data_offsets": [offset, end]]
            offset = end
        }
        let bytes = try JSONSerialization.data(withJSONObject: header)
        var length = UInt64(bytes.count).littleEndian
        var prefix = withUnsafeBytes(of: &length) { Data($0) }
        prefix.append(bytes)
        let file = drafter.appendingPathComponent("model.safetensors")
        try prefix.write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(prefix.count + offset))
        try handle.close()
        let after = try #require(ModelRuntime.inspectLoadingModelMTP(name: "27B", directory: directory))
        #expect(!after.bundleHasMTP)
        #expect(after.bundledDFlash2)
        #expect(after.speculationAvailable)
        #expect(after.familyDefaultOn)
        #expect(!after.speculationBlocked)
    }

    @Test("selected drafter capability and labels agree before loading")
    func selectedDrafterPresentationPolicy() {
        let selected = ModelRuntime.LoadingModelMTPStatus(
            name: "27B",
            bundleHasMTP: false,
            isTargetMTPFamily: true,
            isBlocked: true,
            measuredFamilyAutoDepth: nil,
            selectedDFlash2: true,
            statusLine: "fixture"
        )
        #expect(selected.speculationAvailable)
        #expect(selected.familyDefaultOn)
        #expect(!selected.speculationBlocked)
        #expect(selected.speculationCapabilityDescription == "Compatible selected DFlash 2 drafter detected")
        let bundled = ModelRuntime.LoadingModelMTPStatus(
            name: "27B",
            bundleHasMTP: false,
            isTargetMTPFamily: true,
            isBlocked: false,
            measuredFamilyAutoDepth: nil,
            bundledDFlash2: true,
            statusLine: "fixture"
        )
        #expect(bundled.speculationCapabilityDescription == "Compatible bundled DFlash 2 drafter detected")
    }

    @Test("DeepSeek V4.1 bundled DSpark is discoverable without a native head or model load")
    func bundledDSparkCapabilityBeforeLoad() throws {
        for type in ["deepseek_v41", "deepseek_v41_text"] {
            let directory = try fixture(modelType: type, includeHead: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let absent = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(!absent.speculationAvailable)

            let drafter = directory.appendingPathComponent("dspark")
            try FileManager.default.createDirectory(at: drafter, withIntermediateDirectories: true)
            // Discovery uses the same artifact-presence rule as runtime resolution;
            // no weights are loaded by this fixture.
            try Data([0]).write(to: drafter.appendingPathComponent("dspark.safetensors"))
            let present = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(!present.bundleHasMTP)
            #expect(!present.isTargetMTPFamily)
            #expect(present.speculationAvailable)
            #expect(present.familyDefaultOn)
            #expect(!present.speculationBlocked)
            #expect(present.speculationCapabilityDescription == "Bundled DSpark drafter detected")

            try FileManager.default.removeItem(at: drafter)
            let removed = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(!removed.speculationAvailable)
        }
    }

    @Test("a DSpark-named folder cannot enable another architecture")
    func unrelatedBundledDSparkRejected() throws {
        for type in ["deepseek_v4", "qwen3_5", "llama"] {
            let directory = try fixture(modelType: type, includeHead: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let drafter = directory.appendingPathComponent("dspark")
            try FileManager.default.createDirectory(at: drafter, withIntermediateDirectories: true)
            try Data([0]).write(to: drafter.appendingPathComponent("dspark.safetensors"))
            let status = try #require(ModelRuntime.inspectLoadingModelMTP(name: "DeepSeek-V4.1", directory: directory))
            #expect(!status.speculationAvailable)
        }
    }

    @Test("LiLiCorr remains discoverable before loading a Nemotron target")
    func bundledLiLiCorrCapabilityBeforeLoad() throws {
        for type in ["nemotron_h", "nemotron_h_text"] {
            let directory = try fixture(modelType: type, includeHead: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            try JSONSerialization.data(withJSONObject: ["model_type": type])
                .write(to: directory.appendingPathComponent("config.json"))
            let absent = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(!absent.speculationAvailable)

            let drafter = directory.appendingPathComponent("lilicorr")
            try FileManager.default.createDirectory(at: drafter, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [
                "num_hidden_layers": 2, "dflash_config": ["projector_type": "lilicorr"],
            ]).write(to: drafter.appendingPathComponent("config.json"))
            // Header-only discovery fixture. This does not exercise a drafter forward.
            let header = try JSONSerialization.data(withJSONObject: [
                "lilicorr.context_proj.weight": ["dtype": "F32", "shape": [1, 1], "data_offsets": [0, 4]],
            ])
            var length = UInt64(header.count).littleEndian
            var weights = withUnsafeBytes(of: &length) { Data($0) }
            weights.append(header)
            weights.append(Data(repeating: 0, count: 4))
            try weights.write(to: drafter.appendingPathComponent("model.safetensors"))
            let present = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(present.bundleHasMTP)
            #expect(present.isTargetMTPFamily)
            #expect(present.speculationAvailable)
            #expect(!present.speculationBlocked)

            try FileManager.default.removeItem(at: drafter.appendingPathComponent("model.safetensors"))
            let removed = try #require(ModelRuntime.inspectLoadingModelMTP(name: "local-alias", directory: directory))
            #expect(!removed.speculationAvailable)
        }
    }

    @Test("Ling-3.2-Air (bailing_moe_v3_vl) native MTP and Hy4-flash inline DFly 2 are detected before loading")
    func ling32AirNativeMTPAndHy4DFly2PreloadDetection() throws {
        // Ling-3.2-Air (bailing_moe_v3_vl) with layer-42 MTP tensors
        let lingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-ling32-mtp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lingDir) }
        let lingConfig: [String: Any] = [
            "model_type": "bailing_moe_v3_vl",
            "text_config": [
                "model_type": "bailing_hybrid",
                "hidden_size": 2560,
                "num_hidden_layers": 42,
                "num_experts": 512,
                "num_experts_per_tok": 8,
                "num_nextn_predict_layers": 1,
            ],
            "quantization_config": [
                "quant_method": "compressed-tensors",
                "format": "mixed-precision",
            ],
        ]
        try JSONSerialization.data(withJSONObject: lingConfig)
            .write(to: lingDir.appendingPathComponent("config.json"))
        let lingHeader = try JSONSerialization.data(withJSONObject: [
            "model.word_embeddings.weight": ["dtype": "F32", "shape": [1], "data_offsets": [0, 4]],
            "model.layers.42.enorm.weight": ["dtype": "F32", "shape": [1], "data_offsets": [4, 8]],
            "model.layers.42.hnorm.weight": ["dtype": "F32", "shape": [1], "data_offsets": [8, 12]],
            "model.layers.42.eh_proj.weight": ["dtype": "F32", "shape": [1], "data_offsets": [12, 16]],
        ])
        var lingLen = UInt64(lingHeader.count).littleEndian
        var lingShard = withUnsafeBytes(of: &lingLen) { Data($0) }
        lingShard.append(lingHeader)
        lingShard.append(Data(repeating: 0, count: 16))
        try lingShard.write(to: lingDir.appendingPathComponent("model.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "model.word_embeddings.weight": "model.safetensors",
                "model.layers.42.enorm.weight": "model.safetensors",
                "model.layers.42.hnorm.weight": "model.safetensors",
                "model.layers.42.eh_proj.weight": "model.safetensors",
            ]
        ]).write(to: lingDir.appendingPathComponent("model.safetensors.index.json"))

        let lingStatus = try #require(
            ModelRuntime.inspectLoadingModelMTP(name: "dealignai/Ling-3.2-Air-UNCENSORED-MXFP4", directory: lingDir)
        )
        #expect(lingStatus.bundleHasMTP)
        #expect(lingStatus.isTargetMTPFamily)
        #expect(lingStatus.measuredFamilyAutoDepth == 1)
        #expect(lingStatus.speculationAvailable)
        #expect(lingStatus.familyDefaultOn)
        #expect(!lingStatus.speculationBlocked)
        #expect(lingStatus.speculationCapabilityDescription == "MTP head detected · auto depth 1")

        // Ling-3.2-Air JANGHT2.5 (`OsaurusAI/Ling-3.2-Air-JANGHT2.5`) with jang_config.json + layer-42 MTP tensors
        let lingJangDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-ling32-janght-mtp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lingJangDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lingJangDir) }
        let lingJangConfig: [String: Any] = [
            "model_type": "bailing_moe_v3_vl",
            "text_config": [
                "model_type": "bailing_hybrid",
                "hidden_size": 2560,
                "num_hidden_layers": 42,
                "num_experts": 512,
                "num_experts_per_tok": 8,
                "num_nextn_predict_layers": 1,
            ],
            "quantization": [
                "group_size": 64,
                "bits": 8,
                "mode": "affine",
                "model.layers.42.mlp.switch_mlp.gate_proj": ["mode": "jangt", "kbits": 2],
            ],
            "jangtq": ["format": "jangtq2", "version": 2],
            "jangt": ["format": "jangt", "version": 1],
        ]
        try JSONSerialization.data(withJSONObject: lingJangConfig)
            .write(to: lingJangDir.appendingPathComponent("config.json"))
        try JSONSerialization.data(withJSONObject: ["format": "jangtq2", "format_version": 2])
            .write(to: lingJangDir.appendingPathComponent("jang_config.json"))
        try lingShard.write(to: lingJangDir.appendingPathComponent("model.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "model.word_embeddings.weight": "model.safetensors",
                "model.layers.42.enorm.weight": "model.safetensors",
                "model.layers.42.hnorm.weight": "model.safetensors",
                "model.layers.42.eh_proj.weight": "model.safetensors",
            ]
        ]).write(to: lingJangDir.appendingPathComponent("model.safetensors.index.json"))

        let lingJangStatus = try #require(
            ModelRuntime.inspectLoadingModelMTP(name: "OsaurusAI/Ling-3.2-Air-JANGHT2.5", directory: lingJangDir)
        )
        #expect(lingJangStatus.bundleHasMTP)
        #expect(lingJangStatus.isTargetMTPFamily)
        #expect(lingJangStatus.measuredFamilyAutoDepth == 1)
        #expect(lingJangStatus.speculationAvailable)
        #expect(lingJangStatus.familyDefaultOn)
        #expect(!lingJangStatus.speculationBlocked)
        #expect(lingJangStatus.speculationCapabilityDescription == "MTP head detected · auto depth 1")

        // Hy4-flash inline DFly 2
        let hy4Dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-hy4-dfly2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: hy4Dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: hy4Dir) }
        try JSONSerialization.data(withJSONObject: ["model_type": "hy_v4_flash"])
            .write(to: hy4Dir.appendingPathComponent("config.json"))
        let hy4Header = try JSONSerialization.data(withJSONObject: [
            "model.embed_tokens.weight": ["dtype": "F32", "shape": [1], "data_offsets": [0, 4]],
            "model.dfly_layers.0.input_layernorm.weight": ["dtype": "F32", "shape": [1], "data_offsets": [4, 8]],
        ])
        var hy4Len = UInt64(hy4Header.count).littleEndian
        var hy4Shard = withUnsafeBytes(of: &hy4Len) { Data($0) }
        hy4Shard.append(hy4Header)
        hy4Shard.append(Data(repeating: 0, count: 8))
        try hy4Shard.write(to: hy4Dir.appendingPathComponent("model.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": [
                "model.embed_tokens.weight": "model.safetensors",
                "model.dfly_layers.0.input_layernorm.weight": "model.safetensors",
            ]
        ]).write(to: hy4Dir.appendingPathComponent("model.safetensors.index.json"))

        let hy4Status = try #require(
            ModelRuntime.inspectLoadingModelMTP(name: "Hy4-flash-UNCENSORED-MXFP4", directory: hy4Dir)
        )
        #expect(hy4Status.bundledDFly2)
        #expect(!hy4Status.bundledDSpark)
        #expect(hy4Status.speculationAvailable)
        #expect(hy4Status.familyDefaultOn)
        #expect(!hy4Status.speculationBlocked)
        #expect(hy4Status.speculationCapabilityDescription == "Bundled DFly 2 drafter detected")
    }

    @Test("bundled and selected drafters retain their capability independently of native tuning")
    func drafterPresentationParity() {
        for strategy in ["dflash2", "selected", "uno", "dspark", "dfly2"] {
            var status = ModelRuntime.LoadingModelMTPStatus(
                name: "local-alias", bundleHasMTP: false, isTargetMTPFamily: false,
                isBlocked: true, measuredFamilyAutoDepth: nil, statusLine: "mtp: none")
            switch strategy {
            case "dflash2": status.bundledDFlash2 = true
            case "selected": status.selectedDFlash2 = true
            case "uno": status.bundledUno = true
            case "dfly2": status.bundledDFly2 = true
            default: status.bundledDSpark = true
            }
            #expect(status.speculationAvailable)
            #expect(status.familyDefaultOn)
            #expect(!status.speculationBlocked)
        }
        var both = ModelRuntime.LoadingModelMTPStatus(
            name: "inkling-dflash2", bundleHasMTP: false, isTargetMTPFamily: false,
            isBlocked: false, measuredFamilyAutoDepth: nil, bundledDFlash2: true,
            bundledDedicatedDFlash2: true, bundledDSpark: true, statusLine: "mtp: none")
        #expect(both.speculationAvailable)
        #expect(both.familyDefaultOn)
        #expect(both.speculationCapabilityDescription == "Compatible bundled DFlash 2 drafter detected")
        #expect(both.speculationMethodBadge == "DFlash 2")
        #expect(
            FloatingInputCard.speculativeDecodingOptionLabel(detectedMethod: both.speculationMethodBadge)
                == "Speculative Decoding (DFlash 2)")
        both.bundledDedicatedDFlash2 = false
        #expect(both.speculationCapabilityDescription == "Bundled DSpark drafter detected")
        #expect(both.speculationMethodBadge == "DSpark")
        #expect(
            FloatingInputCard.speculativeDecodingOptionLabel(detectedMethod: both.speculationMethodBadge)
                == "Speculative Decoding (DSpark)")
        let dfly = ModelRuntime.LoadingModelMTPStatus(
            name: "hy4", bundleHasMTP: false, isTargetMTPFamily: false,
            isBlocked: false, measuredFamilyAutoDepth: nil, bundledDFly2: true, statusLine: "mtp: none")
        #expect(dfly.speculationMethodBadge == "DFly 2")
        let uno = ModelRuntime.LoadingModelMTPStatus(
            name: "uno-model", bundleHasMTP: false, isTargetMTPFamily: false,
            isBlocked: false, measuredFamilyAutoDepth: nil, bundledUno: true, statusLine: "mtp: none")
        #expect(uno.speculationMethodBadge == "Uno")
        let native = ModelRuntime.LoadingModelMTPStatus(
            name: "raptor", bundleHasMTP: true, isTargetMTPFamily: true,
            isBlocked: false, measuredFamilyAutoDepth: 2, statusLine: "mtp: ready")
        #expect(native.speculationMethodBadge == "Native MTP")
        #expect(FloatingInputCard.speculativeDecodingOptionLabel(detectedMethod: nil) == "Speculative Decoding")
    }

    private func fixture(
        modelType: String,
        format: String = "affine",
        indexedHead: Bool = true,
        includeHead: Bool = true
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-mtp-preload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config: [String: Any] = [
            "model_type": modelType,
            "text_config": ["model_type": modelType + "_text", "mtp_num_hidden_layers": 1],
            "quantization": ["mode": format, "bits": format == "jangh" ? 2 : 4, "group_size": 64],
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: directory.appendingPathComponent("config.json"))
        let head = "mtp.fc.weight", trunk = "model.embed_tokens.weight"
        var header: [String: Any] = [trunk: ["dtype": "F32", "shape": [1], "data_offsets": [0, 4]]]
        if includeHead { header[head] = ["dtype": "F32", "shape": [1], "data_offsets": [4, 8]] }
        let json = try JSONSerialization.data(withJSONObject: header)
        var length = UInt64(json.count).littleEndian
        var file = Data()
        withUnsafeBytes(of: &length) { file.append(contentsOf: $0) }
        file.append(json)
        file.append(Data(repeating: 0, count: includeHead ? 8 : 4))
        try file.write(to: directory.appendingPathComponent("model.safetensors"))
        var weightMap = [trunk: "model.safetensors"]
        if includeHead && indexedHead { weightMap[head] = "model.safetensors" }
        try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
            .write(to: directory.appendingPathComponent("model.safetensors.index.json"))
        return directory
    }
}
